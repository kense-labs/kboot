# `kboot-queue`：`@Job` 编译期派发、幂等唯一入队与 `lease_epoch` 租约围栏

> **所属子包**：`packages/kboot-queue/kboot_queue.k`（954 行，100% Pure K）  
> **形式化验证**：`specs/tla/JobQueueLease.tla`（SingleActiveLease · NoStaleComplete · NoLostJob）  
> **核心职责**：直接基于业务数据库（SQLite WAL / PostgreSQL）构建事务级持久化队列，彻底消灭“DB 提交但 MQ 丢消息”的双写难题，并用单调 `lease_epoch` 围栏防止僵尸 Worker 双提交。

## 1. 任务状态机与数据结构

`_kboot_jobs` 表中的任务严格遵循 5 个状态值：
- `"pending"`：待认领（当 `available_at_ms <= now_ms` 时可被领取）
- `"running"`：已被某个 Worker 原子认领，并持有递增 `lease_epoch` 与 `lease_expires_at_ms`
- `"completed"`：执行成功
- `"failed"`：重试次数耗尽，进入死信队列（DLQ）
- `"waiting_chain"`：父子链下游任务，等待父任务完成时原子激活

## 2. 入队、认领与围栏完成 API 参考

| 函数 / 方法 | 签名 | 行为与并发保证 |
| :--- | :--- | :--- |
| `enqueue` | `enqueue(db, queue, job_name, payload_json, delay_ms, max_retries, batch_id, id_out&) -> DomainError` | 插入一条 `"pending"` 任务；可在 `db.transaction()` 内与业务表同提交 |
| `enqueue_unique` | `enqueue_unique(db, queue, job_name, payload_json, idempotency_key, delay_ms, max_retries, batch_id, id_out&) -> bool, DomainError` | 基于 `(queue, idempotency_key)` 唯一索引幂等入队；已存在时返回 `created=false` 与原 `job_id` |
| `claim_next_with_lease` | `claim_next_with_lease(db, queue, now_ms, lease_ms, job_out&, pay_out&) -> bool, DomainError` | 原子认领到期最早的一条 `"pending"` 任务，递增 `lease_epoch` 与 `attempts` |
| `claim_next` | `claim_next(db, queue, now_ms, job_out&, pay_out&) -> bool, DomainError` | 使用默认租约时长快捷认领 |
| `reclaim_expired_leases` | `reclaim_expired_leases(db, queue, now_ms) -> i64, DomainError` | 回收崩溃 Worker 留下的超时 `"running"` 租约（超过 `max_retries` 直接转 `"failed"`） |
| `job_complete` / `job.complete(db)` | `job_complete(db, job) -> DomainError` | 带 `WHERE id=? AND status='running' AND lease_epoch=?` 围栏提交；过期僵尸返回 `err_concurrency` |
| `run_worker_once<Ctx>` | `run_worker_once(db, ctx&, queue, now_ms, lease_ms) -> bool, DomainError` | 一站式 Worker 循环步：回收过期租约 -> 认领 -> 静态派发 `@Job` -> 自动完成或退避失败 |
| `WorkerPoolControl` / `run_worker_pool` / `run_worker_pool_async` | `using var ctrl = worker_pool_control_open(4); run_worker_pool(db, ctx, "default", ctrl)` | 基于 `task_scope()` 的有界并发 Worker 池与优雅停机排空（`worker_pool_begin_stop` 立即停领并等待在途归零，经 `AsyncWorkerPoolDrain.tla` 证明） |
| `queue_count_status` | `queue_count_status(db, queue, status) -> i64` | 观测指定队列各状态任务数 |

## 3. `@Job` 声明与同事务唯一入队示例

```k
@Job("default", 3)
async fn kboot_jobs::send_receipt(
    db: Db, ctx: const AppCtx&, job: ClaimedJob, payload: const u8[:]
) -> DomainError {
    let _ = db; let _ = job;
    // 处理 JSON 载荷，返回 ok_err() 标记成功，返回非 ok 自动指数退避重试
    ctx.receipts_sent += 1;
    return kboot_ddd::ok_err();
}

// 与订单创建共享同一个 ACID 事务：提交必入队，回滚零脏任务
let tx_err = ctx.db.transaction() {
    ctx.db.insert(order).and_then() {
        var jid: u8[>..] = [];
        let _, qerr = kboot_queue::enqueue_unique(
            ctx.db, "default", "send_receipt", pay[..], order.id[..], 0, 3, "", jid
        );
        qerr
    }
};
```

- 下一篇：[kboot-queue · 父子任务链与批处理进度](kboot-queue-chains-cron.html) · [kboot-queue · 退避重试、DLQ 重放与 @Scheduled Cron](kboot-queue-dlq-cron.html)
- 教材配套：[第 7 章 · 持久化队列、租约围栏、父子链与 Cron](../tutorial/ch07-queues-cron.html)
