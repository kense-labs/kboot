# `kboot-queue`：指数退避重试、死信重放（DLQ）与集群防重 `@Scheduled` Cron

> **源码位置**：`packages/kboot-queue/kboot_queue.k`（L539–L947）  
> **核心职责**：提供带租约围栏的指数退避重试与死信队列重放，以及纯 K 5 字段 Cron 表达式解析器与数据库条件防重的多进程定时任务调度。

## 1. 失败退避重试与 DLQ 运维 API

| 函数 / 方法 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `job_fail` / `job.fail` | `job_fail(db, job, reason, base_backoff_ms) -> bool, DomainError` | 若 `attempts < max_retries`，按指数退避推迟 `available_at_ms` 并重置为 `"pending"`（返回 `dead=false`）；若耗尽重试则转入 `"failed"` 死信并级联失败下游链（返回 `dead=true`） |
| `job_replay_dead_letter` | `job_replay_dead_letter(db, job_id, now_ms) -> bool` | 将死信任务重置 `attempts=0`、状态恢复为 `"pending"` 并级联恢复下游 `"waiting_chain"` |
| `jobs_manifest_json` | `jobs_manifest_json(out&)` | 编译期导出全部 `@Job` 与 `@Scheduled` 注册清单 JSON |

## 2. 5 字段纯 K Cron 引擎与集群防重调度

支持标准 5 字段 UTC Cron 语法 `minute hour dom month dow`，全面支持通配符 `*`、步进 `*/5`、范围 `1-5`、逗号列表 `0,15,30,45` 与星期 `0`/`7`（均为周日）：

| 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `cron_matches` | `cron_matches(expr, minute, hour, dom, month, dow) -> bool` | 纯函数校验指定 UTC 时间点是否命中 Cron 表达式 |
| `utc_parts_from_ms` | `utc_parts_from_ms(now_ms) -> minute, hour, dom, month, dow` | 从 Unix 毫秒时间戳零依赖拆解 UTC 日历分量 |
| `schedule_register` | `schedule_register(db, name, cron_expr, interval_ms, first_run_ms) -> DomainError` | 在 `_kboot_schedules` 中幂等注册定时计划 |
| `schedule_claim_due` | `schedule_claim_due(db, name, now_ms, next_run_ms) -> bool` | 原子条件更新 `WHERE name=? AND next_run_ms<=?`，确保多进程集群同一时间窗**严格仅触发一次** |
| `tick_scheduled_jobs<Ctx>` | `tick_scheduled_jobs(db, ctx&, now_ms) -> i64` | 遍历所有 `kboot_jobs::*` 上的 `@Scheduled` 函数并触发到期任务（`kboot::run_app_tick` 自动调用） |

## 3. `@Scheduled` 声明与 Cron 单测示例

```k
@Scheduled("*/15 * * * *", "prune_orphan_uploads")
async fn kboot_jobs::prune_orphan_uploads(db: Db, ctx: const AppCtx&, now_ms: i64) -> DomainError {
    let _ = ctx;
    let _ = kboot_orm::cache_prune_expired(db, now_ms);
    return kboot_ddd::ok_err();
}

// 单元测试：校验工作日 09:00 表达式
assert(kboot_queue::cron_matches("0 9 * * 1-5", 0, 9, 6, 4, 1));  // 周一 09:00 -> true
assert(!kboot_queue::cron_matches("0 9 * * 1-5", 0, 9, 5, 4, 0)); // 周日 09:00 -> false
```

- 上一篇：[kboot-queue · 父子任务链与批处理进度](kboot-queue-chains-cron.html)
- 教材配套：[第 7 章 · 持久化队列、租约围栏、父子链与 Cron](../tutorial/ch07-queues-cron.html)
