# 第 7 章：持久化队列、租约围栏、父子任务链、批处理与 Cron

> 本章目标：掌握 `kboot-queue` 的全套可靠异步任务原语——使用 `@Job` 与 `enqueue_unique` 实现与业务事务同提交的零丢失入队，理解 `lease_epoch` 租约围栏如何阻止僵尸 Worker 双提交（`JobQueueLease.tla`），编排 `enqueue_chain_next` 父子任务链（`JobChainHandoff.tla`）与批处理进度追踪，并用 `@Scheduled` 运行带集群防重的 Cron 调度。

## 7.1 为什么用 SQLite/PG 持久化队列替代独立内存 Broker

对于绝大多数业务系统，单独维护一套 Redis + RabbitMQ + Celery 不仅增加了运维面，更引入了致命的**双写不一致问题**：数据库订单已提交，但往 Broker 发消息时网络超时，导致任务永久丢失。

`kboot-queue` 直接运行在业务同一个 `Db` 实例的 `_kboot_jobs` / `_kboot_job_batches` / `_kboot_schedules` 表中：
- 业务表写入与 `kboot_queue::enqueue_unique(...)` 处于**同一个 ACID 事务**。
- 提交即保证任务必存在，回滚即保证零僵尸任务。

## 7.2 声明 `@Job` 处理器与幂等唯一入队

在 `kboot_jobs` 命名空间定义任务处理器，入队时使用 `enqueue_unique` 传入业务幂等键（如 `order.id`），确保即使上游重复提交也不会产生重复任务：

```k
@Job("billing", 3) // 队列名 "billing"，最大重试 3 次
async fn kboot_jobs::send_receipt(
    db: Db,
    ctx: const AppCtx&,
    job: ClaimedJob,
    payload: const u8[:]
) -> DomainError {
    let _ = db; let _ = job;
    // 解析 payload 并调用邮件/通知网关
    ctx.receipts_sent += 1;
    return kboot_ddd::ok_err();
}

fn enqueue_receipt_in_tx(db: const Db&, order_id: const u8[:], payload: const u8[:]) -> DomainError {
    var job_id: u8[>..] = [];
    // 若同一 (queue, idempotency_key) 已存在，created=false 且返回已有 job_id
    let created, err = kboot_queue::enqueue_unique(
        db, "billing", "send_receipt", payload, order_id, 0, 3, "", job_id
    );
    let _ = created;
    return err;
}
```

`_kboot_jobs` 任务状态机严格包含 5 个状态值：
- `"pending"`：待领取（受 `available_at_ms` 延迟时间控制）
- `"running"`：已被某个 Worker 认领并持有租约
- `"completed"`：执行成功
- `"failed"`：重试耗尽，进入死信队列（DLQ）
- `"waiting_chain"`：父子链中的下游任务，等待父任务完成后原子激活

## 7.3 `lease_epoch` 租约围栏：彻底杜绝僵尸 Worker 双提交

设想场景：Worker A 领取了任务 `job_1`（`lease_epoch = 1`，租约 30 秒），但因 GC 或网络抖动卡顿了 40 秒。第 31 秒时，`reclaim_expired_leases` 回收了租约，Worker B 重新领取了 `job_1`（`lease_epoch = 2`）。第 40 秒时 Worker A 苏醒并尝试调用 `job_complete(db, job_a)`。

在 `kboot-queue` 中，`job_complete` 与 `job_fail` 的 SQL 更新条件强制携带 `WHERE id = ? AND status = 'running' AND lease_epoch = ?`：
- Worker A 携带的 `lease_epoch = 1` 与数据库中最新的 `2` 不匹配，更新受影响行数为 `0`，框架立即返回 `err_concurrency("stale job lease")`！
- 该不变量已由 `specs/tla/JobQueueLease.tla` 在多 Worker 并发崩溃与超时场景下穷举证明。

```k
// Worker 循环一步：自动回收过期租约 -> 原子认领 -> 派发 @Job -> 完成或退避重试
let ran, err = kboot_queue::run_worker_once(db, ctx, "billing", kboot_ddd::now_ms(), 30000);
```

## 7.4 父子任务链（`enqueue_chain_next`）与级联故障/恢复

需要严格先后顺序的流水线（例如：`download_statement` -> `parse_rows` -> `emit_tax_report`）可用 `enqueue_chain_next` 串联：

```k
var j1: u8[>..] = [];
var j2: u8[>..] = [];
var j3: u8[>..] = [];
assert(kboot_queue::enqueue(db, "etl", "download_statement", "{\"m\":\"2026-04\"}", 0, 3, "", j1).is_ok());
assert(kboot_queue::enqueue_chain_next(db, j1[..], "etl", "parse_rows", "{}", 3, j2).is_ok());
assert(kboot_queue::enqueue_chain_next(db, j2[..], "etl", "emit_tax_report", "{}", 3, j3).is_ok());
```

其核心安全机制（经 `specs/tla/JobChainHandoff.tla` 形式化验证）：
1. 创建 `j2` 时，它处于 `"waiting_chain"` 状态，Worker 绝不会提前抢跑。
2. 当 `j1` 调用 `job_complete` 时，**在同一事务内**将 `j1` 置为 `"completed"` 并把 `j2` 激活为 `"pending"`。
3. 若 `j1` 彻底失败进入 DLQ，`cascade_fail_chain` 自动把整条下游链（`j2`、`j3`）级联标为 `"failed"`，防止永远悬挂。
4. 运维修复 Bug 后只需对根任务 `j1` 调用 `kboot_queue::job_replay_dead_letter(db, j1[..], now_ms)`，`cascade_restore_chain` 自动把 `j2`、`j3` 恢复为 `"waiting_chain"` 并重新执行整条流水线！

## 7.5 批处理（Batch）与 `@Scheduled` 集群防重 Cron

```k
// 1. 批处理进度追踪：创建 Batch 并把 batch_id 传入每个子任务的 enqueue
var bid: u8[>..] = [];
assert(kboot_queue::batch_create(db, "april-invoices", 100, bid).is_ok());

// 2. 编译期声明 5 字段 Cron 定时任务（由 serve_app 周期 tick 自动触发）
@Scheduled("*/5 * * * *", "reconcile_ledger")
async fn kboot_jobs::reconcile_ledger(db: Db, ctx: const AppCtx&, now_ms: i64) -> DomainError {
    let _ = db; let _ = ctx; let _ = now_ms;
    return kboot_ddd::ok_err();
}
```

多进程集群同时调用 `kboot_queue::tick_scheduled_jobs(db, ctx, now_ms)` 时，底层 `schedule_claim_due` 使用数据库条件更新 `WHERE name = ? AND next_run_ms <= ?`，确保**同一时间窗全集群严格只触发一次**。

## 7.6 动手练习

1. 在单元测试中串联 3 个任务 `step1 -> step2 -> step3`，故意让 `step1` 连续失败耗尽重试，验证 `step2` 与 `step3` 自动进入 `"failed"`；随后调用 `job_replay_dead_letter` 重放 `step1`，验证整条链恢复并全部成功执行。
2. 用 `kboot_queue::cron_matches("0 9 * * 1-5", 0, 9, 6, 4, 1)` 验证工作日早上 9 点 Cron 表达式匹配边界。

- 上一章：[第 6 章 · 实时协同与 Inertia v2](ch06-realtime-inertia.html)
- 下一章：[第 8 章 · 记忆化工作流、零丢唤醒信号与 Saga 补偿](ch08-workflows-saga.html)
- 延伸参考：[kboot-queue 入队与租约围栏](../packages/kboot-queue.html) · [kboot-queue 任务链与批处理](../packages/kboot-queue-chains-cron.html) · [kboot-queue 退避、DLQ 与 Cron](../packages/kboot-queue-dlq-cron.html)
