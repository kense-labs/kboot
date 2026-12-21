# Chapter 16 · ACID Job Queues, `lease_epoch` Fencing & `task_scope()` Worker Pools

Splitting domain state in SQL from background jobs in a separate broker introduces dual-write split-brain on crashes and doubles operational latency. `kboot-queue` stores `_kboot_jobs` inside the same ACID database as your aggregates—sustaining **`157.9K ops/s`** durable enqueue+claim+fenced-ACK (`1.15x` faster than Rust)—while fencing zombie workers with monotonic `lease_epoch` tokens and draining bounded `task_scope()` worker pools cleanly on `SIGTERM`.

---

## 16.1 Transactional Enqueue & Unique Deduplication (`enqueue` / `enqueue_unique`)

Because `kboot_queue::enqueue` (`packages/kboot-queue/kboot_queue.k:89`) and `kboot_queue::enqueue_unique` (`kboot_queue.k:105`) execute on your command handler's `tx.db` inside `using var tx = kboot_orm::tx_guard_begin(ctx.db)`:
- If the domain write fails and `tx` rolls back, the background job never exists.
- If `tx_guard_commit(tx)` succeeds, the job enters the WAL frame atomically with the order row.
- `enqueue_unique` enforces uniqueness across non-terminal rows by `unique_key` so duplicate webhooks never fan out duplicate work.

---

## 16.2 Monotonic `lease_epoch` Zombie Fencing (`JobQueueLease.tla`)

Under OS scheduler pauses, virtual-machine live migrations, or slow downstream HTTP calls, a worker can freeze for 35 seconds while its 30-second lease expires:

```
t = 0s   Worker A claims job #42 -> status='running', lease_epoch=1, lease_until=30s
t = 31s  reclaim_expired_leases resets job #42 -> status='pending'
t = 32s  Worker B claims job #42 -> status='running', lease_epoch=2, lease_until=62s
t = 33s  Worker A unfreezes and attempts to mark job #42 completed (or failed!)
```

<!-- KB_LAB:tla_lease_fence -->

Every claim increments `lease_epoch = lease_epoch + 1`, and both `kboot_queue::job_lease_complete` (`kboot_queue.k:1069`) and `kboot_queue::job_lease_fail` (`kboot_queue.k:1081`) execute:

```sql
UPDATE _kboot_jobs
SET status = 'completed', completed_at_ms = ?, updated_at_ms = ?
WHERE id = ? AND status = 'running' AND lease_epoch = ?
```

Worker A's stale `lease_epoch = 1` matches `0` rows (`sqlite_changes == 0`), preventing corrupted job state and double-counted batch completions (`JobQueueLease.tla`: `BatchCountAtMostOne`, `SingleActiveOwner`, `AttemptsBounded`).

---

## 16.3 Parent -> Child Chains (`JobChainHandoff.tla`) & Cancel-Safe `JobLeaseGuard`

- **Parent -> Child Handoff**: `kboot_queue::enqueue_chain_next` (`kboot_queue.k:157`) inserts child rows in `'waiting_parent'`. The parent's fenced completion flips children to `'pending'` in the same SQL transaction (`ChildNeverRunsBeforeParentDone`).
- **Cancel-Safe Lease Release (`AsyncJobLeaseCancel.tla`)**: `using var g = kboot_queue::job_lease_claim_using(...)` (`kboot_queue.k:1008`) automatically releases the job back to `'pending'` (fenced by `g.lease_epoch`) inside `dispose(g)` if the fiber is cancelled before `job_lease_complete` or `job_lease_fail`—avoiding 30-second dead waits on shutdown.

---

## 16.4 48-Byte Single-Cache-Line `WorkerPoolControl` & `task_scope()` Drain (`AsyncWorkerPoolDrain.tla`)

`kboot_queue::WorkerPoolControl` (`kboot_queue.k:1136`) packs all pool coordination state into **48 bytes (1 single 64-byte L1d cache line)**: `[+0]=stopping, [+8]=in_flight, [+16]=claimed, [+24]=completed, [+32]=failed, [+40]=max_concurrency`.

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
    scope.join_all();   // Drains every in-flight job to 0 before returning!
}
```

For embedding a worker inside `tasks::join2` or `tasks::timeout`, `kboot_queue::run_worker_pool_async` (`kboot_queue.k:1284`) provides a borrow-free cooperative loop (`await delay_ms(eff_poll)`). `AsyncWorkerPoolDrain.tla` proves `0 <= in_flight <= max_concurrency`, zero claims after `worker_pool_begin_stop`, and `in_flight == 0` upon exit.

---

Next: **[Chapter 17 · Memoized Workflows, 6-Step Atomic Signals, Sagas & AI Budget Guards →](ch17-durable-workflows-signals-sagas.md)**
