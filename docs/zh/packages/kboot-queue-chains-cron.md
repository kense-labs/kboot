# `kboot-queue`：父子任务链（`enqueue_chain_next`）与批处理（Batch）

> **源码位置**：`packages/kboot-queue/kboot_queue.k`（L153–L294, L445–L689）  
> **形式化验证**：`specs/tla/JobChainHandoff.tla`（AtomicChainHandoff · NoOrphanWaitingChain · CascadeRestore）

## 1. 父子任务链的原子交接语义

多阶段异步流水线（例如 `fetch_csv -> normalize_rows -> emit_invoice`）需要保证严格先后顺序且在故障时绝不悬挂孤儿任务。`kboot-queue` 的任务链由 4 个原子保障构成：

1. **防抢跑**：通过 `enqueue_chain_next(db, parent_id, ...)` 创建的子任务初始状态为 `"waiting_chain"`，Worker 绝不会在父任务完成前认领它。
2. **同事务交接**：父任务调用 `job_complete(db, job)` 时，在同一个数据库事务内将父任务置为 `"completed"` 并把 `chain_next_id` 指向的子任务原子激活为 `"pending"`。
3. **竞态补挂保护**：即便在调用 `enqueue_chain_next` 的瞬间父任务已经完成，引擎也会自动检测父状态并直接把子任务激活为 `"pending"`（零丢激活）。
4. **级联失败与一键级联恢复**：父任务彻底进入死信（`"failed"`）时，`cascade_fail_chain` 自动把所有下游链节点标为 `"failed"`；人工修复 Bug 后只需对根任务调用 `job_replay_dead_letter`，`cascade_restore_chain` 自动把整条下游链恢复为 `"waiting_chain"` 重新跑完！

## 2. 链与批处理 API 参考

| 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `enqueue_chain_next` | `enqueue_chain_next(db, parent_job_id, queue, job_name, payload_json, max_retries, child_id_out&) -> DomainError` | 将子任务挂载到父任务的 `chain_next_id` 下游 |
| `batch_create` | `batch_create(db, name, total_jobs, id_out&) -> DomainError` | 在 `_kboot_job_batches` 中注册批处理元数据，自动随子任务完成/失败更新进度计数 |
| `cascade_fail_chain` | `cascade_fail_chain(db, start_next_id) -> DomainError` | 沿 `chain_next_id` 链表将下游未执行节点级联标记失败 |
| `cascade_restore_chain` | `cascade_restore_chain(db, start_next_id) -> DomainError` | 死信重放根任务时将下游链恢复为 `"waiting_chain"` |

## 3. 完整 3 级任务链 + 故障级联 + 死信重放实战

```k
var j1: u8[>..] = [];
var j2: u8[>..] = [];
var j3: u8[>..] = [];
var batch_id: u8[>..] = [];

assert(kboot_queue::batch_create(db, "monthly-etl", 3, batch_id).is_ok());
assert(kboot_queue::enqueue(db, "etl", "fetch_csv", "{}", 0, 2, batch_id[..], j1).is_ok());
assert(kboot_queue::enqueue_chain_next(db, j1[..], "etl", "parse_csv", "{}", 2, j2).is_ok());
assert(kboot_queue::enqueue_chain_next(db, j2[..], "etl", "build_pdf", "{}", 2, j3).is_ok());

// 此时队列中有 1 个 pending (j1) 和 2 个 waiting_chain (j2, j3)
assert(kboot_queue::queue_count_status(db, "etl", "pending") == 1);
assert(kboot_queue::queue_count_status(db, "etl", "waiting_chain") == 2);

// 若 j1 重试耗尽失败，j1/j2/j3 全部级联进入 failed；修复后只需重放 j1：
let replayed = kboot_queue::job_replay_dead_letter(db, j1[..], kboot_ddd::now_ms());
assert(replayed);
assert(kboot_queue::queue_count_status(db, "etl", "pending") == 1);
assert(kboot_queue::queue_count_status(db, "etl", "waiting_chain") == 2);
```

- 上一篇：[kboot-queue · @Job、唯一入队与租约围栏](kboot-queue.html)
- 下一篇：[kboot-queue · 退避重试、DLQ 重放与 @Scheduled Cron](kboot-queue-dlq-cron.html)
