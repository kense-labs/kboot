# Part IV · Durable Queues, Saga Workflows & Resilient Mesh

Part III covered single-service ACID persistence and multi-tenant isolation. Part IV moves into asynchronous execution and cross-service failure domains: how `kboot-queue` fences zombie workers and drains bounded `task_scope()` worker pools on shutdown; how `kboot-workflow` eliminates lost wakeups and duplicate side effects across multi-hour Sagas; and how `kboot-mesh` and `kboot-realtime` enforce dual-epoch circuit breaking, cancel-safe bulkheads, single-cache-line milli-token rate limiting, idempotent retries, and generation-fenced WebSocket cleanup.

---

## Chapter 13 · ACID Job Queues, Zombie Fencing & `task_scope()` Worker Pools

### 13.1 Transactional Enqueue & Deduplication (`enqueue` / `enqueue_unique`)

When an application writes an order to PostgreSQL/SQLite and pushes a background job to a separate Redis queue, a crash between the two calls leaves either an orphaned job with no order or a paid order that never sends a receipt.

`kboot-queue` stores `_kboot_jobs` in the same database as your domain tables. Calling `kboot_queue::enqueue` (`packages/kboot-queue/kboot_queue.k:89`) or `kboot_queue::enqueue_unique` (`kboot_queue.k:105`) inside your command handler's `using var tx = kboot_orm::tx_guard_begin(ctx.db)` commits both rows atomically—if the aggregate write fails, the job rolls back cleanly. `enqueue_unique` enforces a unique deduplication key (`unique_key`) across non-terminal rows so webhook retries never enqueue duplicate work.

### 13.2 Monotonic `lease_epoch` Zombie Fencing (`JobQueueLease.tla`)

Every lease-based queue must handle the stalled-worker interleaving:

```
t = 0s   Worker A claims job #42 -> status='running', lease_epoch=1, lease_until=30s
t = 31s  Worker A is stalled in a slow SMTP/HTTP call; lease expires.
         reclaim_expired_leases resets job #42 -> status='pending'.
t = 32s  Worker B claims job #42 -> status='running', lease_epoch=2, lease_until=62s.
t = 33s  Worker A resumes and tries to mark job #42 completed (or failed!).
```

Without a monotonic fence, Worker A executes `UPDATE _kboot_jobs SET status = 'completed' WHERE id = 'job_42'`, falsely terminating job #42 (or resetting it for retry while Worker B is still mutating external state) and corrupting batch completion counts.

KBoot increments `lease_epoch = lease_epoch + 1` on every claim and attaches `AND lease_epoch = ?` to every terminal or retry transition (`kboot_queue::job_lease_complete` at `kboot_queue.k:1069` and `kboot_queue::job_lease_fail` at `kboot_queue.k:1081`):

```sql
UPDATE _kboot_jobs
SET status = 'completed', completed_at_ms = ?, updated_at_ms = ?
WHERE id = ? AND status = 'running' AND lease_epoch = ?
```

When Worker A submits `lease_epoch = 1` against the row at `lease_epoch = 2`, `sqlite_changes(db.handle) == 0`, the call returns `false`, and batch progress counters are never double-incremented (`JobQueueLease.tla`: `BatchCountAtMostOne`, `SingleActiveOwner`, `AttemptsBounded`).

### 13.3 Parent -> Child Handoff Chains (`JobChainHandoff.tla`)

Multi-stage pipelines (`transcode_video -> generate_thumbnails -> notify_user`) use `kboot_queue::enqueue_chain_next(db, parent_job_id, queue, ...)` (`kboot_queue.k:157`). The child row is inserted in `status = 'waiting_parent'`. Only when the parent's fenced completion succeeds does KBoot promote `WHERE parent_job_id = ? AND status = 'waiting_parent'` to `'pending'` inside the same SQL transaction—preventing both premature child execution and orphaned children after crashes.

### 13.4 Cancel-Safe `JobLeaseGuard` & Bounded `task_scope()` Worker Pools

If a worker fiber is cancelled mid-job (timeout or `SIGTERM`), abandoning the row in `'running'` forces the job to sit idle until `lease_ms` expires (30–60 seconds of dead recovery latency).

`kboot_queue::JobLeaseGuard` (`kboot_queue.k:1008`) solves this with RAII:
- `using var g = kboot_queue::job_lease_claim_using(db, queue, now_ms, lease_ms, payload);`
- If scope exits without calling `kboot_queue::job_lease_complete(g)` or `kboot_queue::job_lease_fail(g, ...)`, `dispose(g)` releases the job back to `'pending'` fenced by `g.lease_epoch` (`AsyncJobLeaseCancel.tla`).

To run bounded concurrent workers with deterministic shutdown drain, `kboot_queue::WorkerPoolControl` (`kboot_queue.k:1136`, 48-byte atomic slab: `[0]=stopping, [8]=in_flight, [16]=claimed, [24]=completed, [32]=failed, [40]=max_concurrency`) drives `kboot_queue::run_worker_pool` (`kboot_queue.k:1233-1280`):

```k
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

For composing a worker directly inside an outer `tasks::join2` or `tasks::timeout` alongside an HTTP server, `kboot_queue::run_worker_pool_async` (`kboot_queue.k:1284`) provides a borrow-free cooperative `async fn` loop using `await delay_ms(eff_poll)`. `AsyncWorkerPoolDrain.tla` proves `0 <= in_flight <= max_concurrency`, zero post-stop claims, and `in_flight == 0` upon return.

---

## Chapter 14 · Durable Workflows, Zero-Lost-Wakeup Signals & Saga Compensation

### 14.1 Memoized Step Execution (`wf_step`)

Durable workflows (`kboot_workflow::wf_start`, `kboot_workflow::wf_step`, `kboot_workflow::wf_complete`) let multi-hour business processes (such as payout approval, KYC checks, and bank settlement) survive restarts without hand-coding state tables:
- Every `kboot_workflow::wf_step(db, workflow_id, step_key, body)` (`packages/kboot-workflow/kboot_workflow.k:141`) checks `_kboot_workflow_steps(workflow_id, step_key)` before invoking `body`.
- On crash recovery and replay, completed steps return their persisted JSON output immediately without re-executing `body`, preventing duplicate payment charges or duplicate notifications.

### 14.2 Six-Step Atomic Signal Consumption (`wf_wait_signal_checked`, `WorkflowSignal.tla`)

The classic distributed signal bug is the **lost-wakeup race**:
1. Workflow checks "has signal `kyc.approved` arrived?" -> sees `false`.
2. Webhook arrives, inserts signal, sees workflow is still `'running'` (not `'waiting_signal'`), and does not wake it.
3. Workflow updates itself to `'waiting_signal'` and sleeps forever.

Inspect how `kboot_workflow::wf_wait_signal_checked` (`kboot_workflow.k:254-345`) closes every edge case inside a single write transaction (`db_begin` / `BEGIN IMMEDIATE`):
1. **Compensation guard**: Checks `wf_is_step_compensated(db, workflow_id, step_key)`—refuses to re-execute a signal step that was already rolled back by Saga compensation (`wf_step_compensated`).
2. **Memoized replay**: Checks `wf_load_step(db, workflow_id, step_key, payload_out)`—if the signal was already consumed in an earlier run, rolls back the read transaction and returns the saved payload immediately.
3. **Terminal immutability**: Queries `SELECT status FROM _kboot_workflows WHERE id = ? LIMIT 1`; refuses to consume signals on `'completed'` or `'failed'` workflows (`wf_already_terminal`).
4. **FIFO signal lookup**: Queries the oldest unconsumed signal:
   ```sql
   SELECT id, payload_json FROM _kboot_workflow_signals
   WHERE workflow_id = ? AND signal_name = ? AND consumed = 0
   ORDER BY created_at_ms ASC LIMIT 1
   ```
5. **Fenced CAS consumption**: If a row exists, executes `UPDATE _kboot_workflow_signals SET consumed = 1 WHERE id = ? AND consumed = 0` and verifies `sqlite_changes(db.handle) == 1` (`wf_signal_raced` if raced), saves the step checkpoint (`wf_save_step`), and updates `_kboot_workflows` back to `status = 'running'`.
6. **Atomic park**: Only if **zero** unconsumed signals exist does the same transaction transition `_kboot_workflows` to `status = 'waiting_signal', waiting_signal = ?` before committing.

For async handlers, `await kboot_workflow::wf_wait_signal_async(...)` (`kboot_workflow.k:1190`) drives `wf_wait_signal_checked` cooperatively without blocking OS threads (`WorkflowSignal.tla`: `NoLostWakeup`, `ExactlyOnceSignalConsume`).

### 14.3 Idempotent Reverse Saga Compensation & AI Budget Ceiling

When Step 3 fails after Steps 1 and 2 have committed external side effects, compensations run in strict reverse order (`2 -> 1`), gated by `kboot_workflow::wf_mark_compensated` (`kboot_workflow.k:173`):

```k
// Reverse Saga compensation — safe to re-run after mid-compensation crash!
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "charge_card") {
    let _ = refund_card_payment(payment_id[..]);
}
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "reserve_inventory") {
    let _ = release_inventory_hold(hold_id[..]);
}
```

Because `wf_mark_compensated` atomically flips the step's status once, a crash between `refund_card_payment` and `release_inventory_hold` replays only the uncompensated step on restart—never double-refunding the card.

For autonomous AI agent loops, `kboot_workflow::wf_budget_charge(db, workflow_id, step_key, units, max_budget)` (`kboot_workflow.k:755`) records idempotent per-step charges and rejects any step that would exceed `max_budget`, while `using var run = kboot_workflow::WorkflowRunGuard` (`kboot_workflow.k:1150`) transitions cancelled runs to `'cancelled'` deterministically (`WorkflowBudgetCancel.tla`).

---

## Chapter 15 · Resilient Service Mesh, Rate Limiting & Real-Time Hubs

### 15.1 Dual-Epoch `checkfree fn` `CircuitBreaker` (`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`)

Look at the real struct layout of `kboot_mesh::CircuitBreaker` (`packages/kboot-mesh/kboot_mesh.k:219-231`):

```k
struct CircuitBreaker {
    state: i32 = 0,               // 0=CB_CLOSED, 1=CB_OPEN, 2=CB_HALF_OPEN
    failure_count: i64 = 0,
    failure_threshold: i64 = 5,
    open_until_ms: i64 = 0,
    reset_timeout_ms: i64 = 10000,
    half_open_in_flight: i64 = 0,
    half_open_max_probes: i64 = 1,
    half_open_successes: i64 = 0,
    success_threshold: i64 = 2,
    half_open_epoch: i64 = 0,     // Incremented on every Open -> HalfOpen transition
    closed_epoch: i64 = 1,        // Incremented on every HalfOpen -> Closed recovery
}
```

Why does `CircuitBreaker` need **two** independent epochs (`closed_epoch` AND `half_open_epoch`)?
1. **Stale `Closed` failure poisoning recovery**: Request #1 enters when `state = CB_CLOSED, closed_epoch = 1`, hangs for 15 seconds while the circuit trips `Open -> HalfOpen -> Closed (closed_epoch = 2)`, and finally times out. Because `cb_record_failure_token` (`kboot_mesh.k:368`) checks `admitted_state == CB_CLOSED && admitted_epoch == cb.closed_epoch`, Request #1's stale `closed_epoch = 1` callback is ignored and cannot immediately re-trip the healthy circuit.
2. **Stale `HalfOpen` probe poisoning a later probe cycle**: Probe A enters at `half_open_epoch = 1`, stalls past `reset_timeout_ms`, and returns after Probe B opened `half_open_epoch = 2`. `cb_record_success_token` (`kboot_mesh.k:320`) and `cb_record_failure_token` reject `admitted_epoch != cb.half_open_epoch`.
3. **Implementation details**: `cb_allow_token`, `cb_record_success_impl`, and `cb_record_failure_impl` are compiler-proven **`checkfree fn`**, compute `open_until_ms` via saturating `kboot_orm::orm_sat_exp_ms` (preventing `i64` wraparound), and synchronize via an 8-byte aligned atomic CAS spinlock (`(ffi::slice_ptr(g_mesh_cb_lock_buf[..]) + 7) & 0xFFFFFFFFFFFFFFF8`). When paired with `tasks::timeout` (`AsyncFanoutTimeout.tla`), a `using` guard guarantees cancelled probes decrement `half_open_in_flight` and record failure so the breaker never wedges permanently in `HalfOpen`.

### 15.2 Cancel-Safe `Bulkhead` (`AsyncBulkheadIsolation.tla`)

`kboot_mesh::Bulkhead` (`kboot_mesh.k:2042`) wraps a 56-byte atomic slab (`[0]=lock, [8]=max_conc, [16]=in_flight, [24]=waiters, [32]=rejected, [40]=closed, [48]=gen`):
- `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms);` (`kboot_mesh.k:2165`) waits cooperatively without blocking OS threads and enforces `0 <= in_flight <= max_conc`.
- If the request times out or is cancelled by its parent `task_scope()`, `BulkheadPermit.dispose()` decrements `in_flight` atomically so permits never leak (`NoPermitLeakOnCancel`).

### 15.3 Single-Cache-Line `TokenBucket` & Full-Jitter `RetryPolicy` (`TokenBucketLimiter.tla`)

`kboot_mesh::TokenBucket` (`kboot_mesh.k:2327-2440`) packs its entire state into **exactly 64 bytes (8 × `i64` = 1 CPU cache line)**:

```
Offset  Word              Purpose
[0]     lock              Spin-64-then-yield CAS spinlock (0=free, 1=held)
[8]     capacity_milli    capacity * 1000 (integer milli-tokens — zero float drift!)
[16]    refill_per_sec    Tokens/sec (= milli-tokens per millisecond!)
[24]    tokens_milli      Current balance strictly clamped to [0, capacity_milli]
[32]    last_refill_ms    Monotonic timestamp of last refill
[40]    total_consumed    Lifetime accepted tokens (conservation telemetry)
[48]    total_rejected    Lifetime rejected calls
[56]    closed            Fail-closed latch set on dispose()
```

Notice the integer math elegance inside `tb_refill_locked` (`kboot_mesh.k:2363-2376`): because `1 token/sec == 1 milli-token/ms`, adding tokens over `elapsed_ms` requires **no division and no floating-point arithmetic**: `add_m = safe_ms * rate`, where `safe_ms` is saturated at `1,000,000` ms before multiplication to eliminate `i64` overflow after long idle intervals!

For retries against rate-limited or recovering upstreams, `kboot_mesh::retry_delay_jitter_ms(policy, attempt_idx, seed)` (`kboot_mesh.k:2449`) computes AWS Full-Jitter backoff in `[0, min(max_delay_ms, base_delay_ms * 2^attempt_idx)]` (with overflow-safe doubling `if ceil >= cap / 2 { ceil = cap; break; }`), dispersing synchronized thundering-herd retries across the recovery window.

### 15.4 Cross-Process `Idempotency-Key` & Atomic KMQ Stream Offsets

- **Fenced `Idempotency-Key` (`IdempotencyInbox.tla`)**: Payment and webhook handlers call `kboot_mesh::idempotency_begin_fenced(db, scope_key, request_hash, ...)` (`kboot_mesh.k:559`):
  - First arrival acquires an in-flight lease with a monotonic `lease_epoch`.
  - Duplicate arrival with identical `request_hash` after completion replays the stored HTTP status and response JSON without re-running domain logic.
  - Duplicate arrival with a **different** `request_hash` fails immediately with `409 Conflict` (exposing client idempotency-key reuse bugs).
  - Completion uses `kboot_mesh::idempotency_complete_fenced(db, scope_key, lease_epoch, ...)` (`kboot_mesh.k:578`) so a stalled worker whose lease expired cannot overwrite a fresh attempt's response.
- **Atomic Stream Offsets (`StreamConsumerOffset.tla`)**: `kboot_mesh::kmq_http_produce_async` (`kboot_mesh.k:1623`) and `kboot_mesh::kmq_http_poll_async` (`kboot_mesh.k:1649`) pair with `kboot_mesh::stream_consume_atomic` (`kboot_mesh.k:876`), executing domain state updates and advancing `_kboot_stream_offsets` in **one SQL transaction** so crashes never skip or double-apply stream messages.

### 15.5 `WsHub` Generation Fencing Against POSIX FD Reuse (`WsHubLifecycle.tla`)

Operating systems aggressively recycle the lowest available file descriptor integer. If Client A disconnects on `fd = 17`, the kernel frequently assigns `fd = 17` to Client B milliseconds later. A background room-cleanup or tenant-revocation loop closing `sock == 17` by raw descriptor number will **disconnect innocent Client B**.

`kboot_realtime::WsHub` (`packages/kboot-realtime/kboot_realtime.k:1045-1297`) assigns a monotonically increasing `conn_gen: i64` to every subscription via `kboot_realtime::ws_hub_subscribe_gen`. Both `kboot_realtime::ws_hub_close_client_fenced(hub, sock, conn_gen)` (`kboot_realtime.k:1091`) and `kboot_realtime::ws_hub_revoke_tenant_actor` (`kboot_realtime.k:1267`) verify `(sock, conn_gen)` atomically under `rt_lock_acquire()` before closing—making cross-client FD-reuse disconnects impossible (`WsHubLifecycle.tla`: `NoCrossClientFdClose`, `NoBroadcastToClosedSocket`).

### 15.6 Part IV Anti-Patterns & Diagnostic Checklist

| Anti-Pattern | Failure Mode | KBoot Remedy |
| :--- | :--- | :--- |
| Calling `cb_record_failure(cb, now)` without `(state, epoch)` tokens | Stale timeout from previous `Closed` epoch re-trips a recovered circuit | Always use `cb_allow_token` + `cb_record_success_token` / `cb_record_failure_token` |
| Fixed exponential retry (`100ms, 200ms, 400ms`) without jitter | Synchronized client retries cause secondary thundering-herd outage | Compute sleep with `kboot_mesh::retry_delay_jitter_ms` |
| Closing WebSocket clients by raw `sock` integer in async tasks | Kernel FD reuse causes stale task to disconnect a newly connected user | Pass `(sock, conn_gen)` to `kboot_realtime::ws_hub_close_client_fenced` |
| Checking signal table outside a write transaction before parking | Lost-wakeup race leaves workflow parked permanently | Use `kboot_workflow::wf_wait_signal_checked` / `wf_wait_signal_async` |
| Enqueueing jobs after `tx_guard_commit` | Process crash between commit and enqueue silently drops background work | Call `kboot_queue::enqueue` / `enqueue_unique` inside the same `using var tx` |

---

Next: **[Part V · Formal Verification Forensics & Production Engineering →](part5-formal-verification-production.md)**
