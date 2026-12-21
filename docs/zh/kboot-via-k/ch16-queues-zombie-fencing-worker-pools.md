# 第 16 章 · ACID 任务队列、`lease_epoch` 围栏与 `task_scope()` 协程池

把领域状态放在 SQL 数据库、却把后台任务扔给独立消息代理，不仅引入双写脑裂，还平白增加一倍网络往返。`kboot-queue` 将 `_kboot_jobs` 直接建在业务同库中——实测持久化入队+领取+围栏确认达 **`157.9K ops/s`**（快于 Rust 1.15 倍），并用单调 `lease_epoch` 阻杀僵尸 Worker、以单缓存行 `WorkerPoolControl` 优雅排空协程池。

---

## 16.1 事务内入队与唯一去重（`enqueue` / `enqueue_unique`）

在命令处理器的 `using var tx = kboot_orm::tx_guard_begin(ctx.db)` 内调用 `kboot_queue::enqueue`（`kboot_queue.k:89`）或 `enqueue_unique`（`kboot_queue.k:105`），业务行与任务行写入同一 WAL 帧：事务回滚则任务从未诞生，提交则立即持久化；`enqueue_unique` 按 `unique_key` 阻止重复 Webhook 派发多份相同任务。

---

## 16.2 单调 `lease_epoch` 僵尸围栏（`JobQueueLease.tla`）

当操作系统调度停顿、虚拟机热迁移或慢速外部 API 让 Worker A 卡住超过 30 秒租约期，Worker B 接管任务推进 `lease_epoch = 2` 后，苏醒的 Worker A 若执行无条件 `UPDATE` 将直接破坏正在执行的任务或令批次完成计数翻倍。

KBoot 在每次领取时递增 `lease_epoch`，且 `kboot_queue::job_lease_complete`（`kboot_queue.k:1069`）与 `job_lease_fail`（`kboot_queue.k:1081`）强制附加条件：

```sql
UPDATE _kboot_jobs
SET status = 'completed', completed_at_ms = ?, updated_at_ms = ?
WHERE id = ? AND status = 'running' AND lease_epoch = ?
```

过期 Worker A 提交 `lease_epoch = 1` 时 `sqlite_changes == 0`，写入被拒（`JobQueueLease.tla`：`BatchCountAtMostOne`、`SingleActiveOwner`、`AttemptsBounded`）。

<!-- KB_LAB:tla_lease_fence -->

---

## 16.3 父子任务链（`JobChainHandoff.tla`）与取消安全 `JobLeaseGuard`

- **父子原子交接**：`kboot_queue::enqueue_chain_next`（`kboot_queue.k:157`）让子任务初始停留在 `'waiting_parent'`，仅当父任务带围栏完成时在同事务翻转为 `'pending'`；
- **取消秒级还租（`AsyncJobLeaseCancel.tla`）**：`using var g = kboot_queue::job_lease_claim_using(...)`（`kboot_queue.k:1008`）在协程提前退出或取消时，由 `dispose(g)` 携 `g.lease_epoch` 立即将任务释放回 `'pending'`，避免死等 30 秒租约超时。

---

## 16.4 48 字节单缓存行 `WorkerPoolControl` 与 `task_scope()` 优雅排空

`kboot_queue::WorkerPoolControl`（`kboot_queue.k:1136`）全部控制字严格装进 **48 字节（1 条 64B L1d 缓存行）**：`[+0]=stopping, [+8]=in_flight, [+16]=claimed, [+24]=completed, [+32]=failed, [+40]=max_concurrency`。

```k
// packages/kboot-queue/kboot_queue.k:1241-1278
task_scope() { scope =>
    loop {
        if worker_pool_is_stopping(ctrl) || is_cancelled() { break; }
        let cur_claimed = ffi::atomic_load_i64(ctrl.ptr + 16);
        if max_jobs > 0 && cur_claimed >= max_jobs { break; }

        let in_f = ffi::atomic_load_i64(ctrl.ptr + 8);
        if in_f < max_conc {
            var payload: u8[>..] = [];
            let lease = job_lease_claim_using(db, queue, kboot_ddd::now_ms(), lease_ms, payload);
            if lease.active {
                idle_polls = 0;
                var pbuf = WorkerPayloadBuf { .. };
                queue_copy_fixed(pbuf.data[..], pbuf.len, payload[..]);
                let _ = ffi::atomic_add_i64(ctrl.ptr + 16, 1);
                let _ = ffi::atomic_add_i64(ctrl.ptr + 8, 1);
                let _ = scope.spawn(worker_pool_run_slot_async(db, ctx, lease, pbuf, ctrl), max_conc);
            } else {
                idle_polls += 1;
                if (idle_polls % 10) == 0 {
                    let _, _ = reclaim_expired_leases(db, queue, kboot_ddd::now_ms());
                }
            }
        }
        var steps: i64 = 0;
        while scope.active() > 0 && steps < 8 { let _ = scope.step(); steps += 1; }
        if scope.active() > 0 { let _ = scope.wait_for(1); } else { sleep_ms(eff_poll); }
    }
    scope.join_all();   // 排空所有在途任务至 0 后才返回！
}
```

需要在外层 `tasks::join2`/`tasks::timeout` 内组合运行时使用无借用版 `kboot_queue::run_worker_pool_async`（`kboot_queue.k:1284`）。`AsyncWorkerPoolDrain.tla` 证明 `0 <= in_flight <= max_concurrency`、停机后零新领单、返回时在途必归零。

---

下一章：**[第 17 章 · 记忆化工作流、六步原子信号协议、Saga 补偿与 AI 预算守卫 →](ch17-durable-workflows-signals-sagas.md)**
