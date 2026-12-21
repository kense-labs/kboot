# Part IV · Durable Queues, Saga Workflows & Resilient Mesh

> **First Principle**: Distributed systems fail in partial, delayed, and duplicated ways. Never assume a worker finished just because its lease expired, never assume a signal arrives after a waiter parks, and never retry or fan out without a monotonic fence, a bounded bulkhead, and jittered backoff.

---

## Chapter 13 · ACID Job Queues, Zombie Fencing & `task_scope()` Worker Pools

### 13.1 Transactional Enqueue & Unique Deduplication

Because `kboot-queue` stores jobs in the same SQLite3/PostgreSQL database as your aggregates, `kboot_queue::enqueue` (`kboot_queue.k:89`) and `kboot_queue::enqueue_unique` (`kboot_queue.k:105`) participate in the **exact same `TxGuard` transaction** as your domain mutation. If the order transaction rolls back, the background job never exists; if it commits, the job is durable immediately—zero Redis split-brain.

### 13.2 Why `lease_epoch` Kills Zombie Workers (`JobQueueLease.tla`)

**The Classic Zombie-Worker Race**:
1. Worker A claims Job #42 (`lease_ms = 30000`) and enters a slow external API call (or OS stall).
2. At `t = 31s`, Worker A's lease expires. Worker B reclaims Job #42 and begins executing it.
3. At `t = 32s`, Worker A wakes up, finishes, and executes `UPDATE _kboot_jobs SET status = 'done' WHERE id = 42`.
4. Without fencing, Worker A marks Job #42 done—or worse, fails it and triggers a retry while Worker B is still mutating downstream state!

**KBoot's Monotonic Epoch Fence**:
- Every claim increments `lease_epoch = lease_epoch + 1` atomically inside `UPDATE ... RETURNING`.
- Both `kboot_queue::job_lease_complete` (`kboot_queue.k:1069`) and `kboot_queue::job_lease_fail` (`kboot_queue.k:1081`) execute:
  ```sql
  UPDATE _kboot_jobs SET status = 'done'
  WHERE id = ? AND status = 'running' AND lease_epoch = ?
  ```
- When Worker A arrives with `lease_epoch = 1` while the row sits at `lease_epoch = 2`, `sqlite_changes == 0` and Worker A's stale ACK/NACK is rejected (`JobQueueLease.tla`: `NoStaleWorkerMutation`, `AtMostOneActiveEpoch`).

### 13.3 Parent → Child Handoff Chains (`JobChainHandoff.tla`)

Multi-stage pipelines (`resize_image` → `run_ocr` → `index_search`) use `kboot_queue::enqueue_chain_next` (`kboot_queue.k:157`). The child job stays in `'waiting_parent'` until the parent's fenced completion atomically flips the child to `'pending'` in one SQL transaction—eliminating orphaned children or premature child execution (`JobChainHandoff.tla`: `ChildNeverRunsBeforeParentDone`).

### 13.4 Cancel-Safe `JobLeaseGuard` & Bounded `run_worker_pool_async`

When a worker task is cancelled mid-job (shutdown signal or timeout), leaving a job stuck in `'running'` until `lease_ms` expires wastes 30+ seconds of recovery latency:
- **`using var guard = kboot_queue::job_lease_claim_using(...)` (`kboot_queue.k:1008`)**: If scope exits before `job_lease_complete(guard)` or `job_lease_fail(guard, ...)`, `JobLeaseGuard.dispose()` automatically releases the job back to `'pending'` (fenced by `lease_epoch`) so another worker picks it up immediately (`AsyncJobLeaseCancel.tla`: `NoOrphanRunningLeaseAfterCancel`).
- **Bounded Concurrent Worker Pools (`AsyncWorkerPoolDrain.tla`)**: `kboot_queue::WorkerPoolControl` (`kboot_queue.k:1136`) pairs with `kboot_queue::run_worker_pool` (`kboot_queue.k:1233`) and `kboot_queue::run_worker_pool_async` (`kboot_queue.k:1284`):
  - Spawns at most `concurrency` worker fibers inside a single `task_scope()`.
  - Atomic `in_flight` counter tracks active jobs (`0 <= in_flight <= concurrency`).
  - On `SIGTERM`, `stop_requested` flips to `true`: idle workers exit immediately without claiming new jobs, while active workers finish or unwind cleanly via `JobLeaseGuard` before `run_worker_pool_async` returns (`DrainImpliesZeroInFlight`, `NoClaimAfterStop`).

---

## Chapter 14 · Durable Workflows, Zero-Lost-Wakeup Signals & Saga Compensation

### 14.1 Memoized Step Execution (`wf_step`)

Durable workflows (`kboot_workflow::wf_start`, `kboot_workflow::wf_step`, `kboot_workflow::wf_complete`) survive process crashes, deploys, and hours-long human approvals without losing progress:
- Every call to `kboot_workflow::wf_step(db, workflow_id, step_key, body)` (`kboot_workflow.k:141`) checks `_kboot_workflow_steps(workflow_id, step_key)` first.
- If the step already completed in a prior run, `wf_step` returns the persisted JSON output **without re-executing `body`** (zero duplicate Stripe charges or duplicate emails).
- Only uncompleted steps run `body` and atomically persist their output before advancing.

### 14.2 Solving the Classic Lost-Wakeup Signal Race (`WorkflowSignal.tla`)

**The Failure Mode**: A payment webhook arrives at the exact microsecond a workflow checks `"is signal 'payment.captured' present?"` (sees `false`) and before it transitions to `'waiting_signal'`. The webhook sees the workflow is not waiting yet and drops the wakeup; the workflow then parks forever.

**KBoot's Atomic `BEGIN IMMEDIATE` Protocol (`kboot_workflow::wf_wait_signal_checked`, `kboot_workflow.k:254`)**:
1. Both `signal_send` and `wf_wait_signal_checked` acquire an immediate write lock (`BEGIN IMMEDIATE`).
2. Inside the transaction, `wf_wait_signal_checked` queries `_kboot_workflow_signals` for `(workflow_id, signal_name, consumed = 0)`:
   - **Already buffered**: marks `consumed = 1` and returns the payload immediately—never parks!
   - **Not present yet**: atomically inserts/updates the workflow state to `'waiting_signal'` **before committing**.
3. Conversely, `signal_send` inserts into `_kboot_workflow_signals` and wakes any `'waiting_signal'` row in the same atomic transaction.
4. For non-blocking async waiting, `await kboot_workflow::wf_wait_signal_async(...)` (`kboot_workflow.k:1190`) yields cooperatively between polls or wake notifications (`WorkflowSignal.tla`: `NoLostWakeup`, `ExactlyOnceSignalConsume`).

### 14.3 Idempotent Reverse Saga Compensation & AI Budget Guards

- **Reverse Saga Compensation**: When Step 3 fails after Steps 1 (`reserve_inventory`) and 2 (`charge_card`) succeeded, the workflow runs compensations in strict reverse order (`2 → 1`), gating each with `kboot_workflow::wf_mark_compensated(db, workflow_id, step_key)` (`kboot_workflow.k:173`). Even if the process crashes halfway through compensation and restarts, already-compensated steps are skipped—never double-refunding a customer.
- **AI / Agent Budget Guard (`WorkflowBudgetCancel.tla`)**: Autonomous agent workflows risk runaway LLM token loops. `kboot_workflow::wf_budget_charge` (`kboot_workflow.k:755`) enforces an atomic per-workflow ceiling keyed by `step_key` (idempotent on replay), while `using var run = kboot_workflow::WorkflowRunGuard` (`kboot_workflow.k:1150`) ensures cancelled or over-budget runs deterministically transition to `'cancelled'` without leaking charges (`BudgetCeilingNeverExceeded`, `IdempotentStepCharge`).

---

## Chapter 15 · Resilient Service Mesh, Rate Limiting & Real-Time Hubs

### 15.1 Epoch-Fenced 3-State `CircuitBreaker` (`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`)

A naive circuit breaker breaks in `HalfOpen`: if two probes slip through—or a probe times out and a stale failure from an earlier `Closed` epoch arrives late—the breaker oscillates or leaks its `half_open_in_flight` slot permanently.

`kboot_mesh::CircuitBreaker` (`kboot_mesh.k:219`) attaches an `(admitted_state, admitted_epoch)` token to every admitted request:
- `kboot_mesh::cb_allow` (`kboot_mesh.k:284`) admits at most 1 probe in `HalfOpen` (strictly atomic CAS on `half_open_in_flight`).
- `kboot_mesh::cb_record_success_token` (`kboot_mesh.k:320`) and `kboot_mesh::cb_record_failure_token` (`kboot_mesh.k:368`) ignore any callback whose `admitted_epoch != cb.epoch`—stale timeouts from an older epoch can never poison a newly recovered `Closed` circuit.
- Paired with `using` RAII inside `tasks::timeout` fan-outs (`AsyncFanoutTimeout.tla`), a cancelled probe always clears `half_open_in_flight` and records failure deterministically—zero permanently stuck `HalfOpen` breakers.

### 15.2 Cancel-Safe `Bulkhead` (`AsyncBulkheadIsolation.tla`)

Slow downstream dependencies starve unrelated endpoints by exhausting shared threads or sockets. `kboot_mesh::Bulkhead` (`kboot_mesh.k:2042`) caps per-dependency concurrency:
- `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms)` (`kboot_mesh.k:2165`) waits without blocking OS threads and enforces `0 <= in_flight <= max_concurrent`.
- If the request times out or is cancelled while holding `permit`, `BulkheadPermit.dispose()` decrements `in_flight` and wakes the next waiter (`NoPermitLeakOnCancel`, `NeverExceedsMaxConcurrent`).

### 15.3 Milli-Token `TokenBucket` & Full-Jitter `RetryPolicy` (`TokenBucketLimiter.tla`)

- **Zero-Float Atomic Rate Limiter (`kboot_mesh::TokenBucket`, `kboot_mesh.k:2330`)**: Tracks tokens in **milli-tokens** (`tokens_milli = capacity * 1000`, integer arithmetic only—no floating-point rounding leaks) inside an atomic slab. `kboot_mesh::token_bucket_try_take` (`kboot_mesh.k:2379`) and `await kboot_mesh::token_bucket_acquire_async` (`kboot_mesh.k:2402`) refill lazily using monotonic time deltas, strictly clamping to `[0, capacity * 1000]` (`TokenBucketLimiter.tla`: `TokensWithinBounds`, `ConservationLaw`).
- **AWS Full-Jitter Backoff (`kboot_mesh::RetryPolicy`, `kboot_mesh.k:2442`)**: Deterministic exponential backoff (`100ms, 200ms, 400ms`) synchronizes thousands of clients into thundering-herd spikes after an outage. `kboot_mesh::retry_delay_jitter_ms(policy, attempt_idx, seed)` (`kboot_mesh.k:2449`) computes `uniform(0, min(max_delay_ms, base_delay_ms * 2^attempt))`, spreading retries smoothly across the entire recovery window.

### 15.4 Cross-Process `Idempotency-Key` & Atomic Stream Offsets

- **`IdempotencyInbox.tla`**: Payment and webhook endpoints pass client `Idempotency-Key` + SHA-256 request body hash into `kboot_mesh::idempotency_begin_fenced` (`kboot_mesh.k:559`). Same key + same hash replays the cached response; same key + **different** hash fails with `409 Conflict` (catching client key reuse bugs); completion uses `kboot_mesh::idempotency_complete_fenced` (`kboot_mesh.k:578`) fenced by `lease_epoch` so a slow timed-out worker cannot overwrite a fresh attempt.
- **Exactly-Once KMQ Stream Offsets (`StreamConsumerOffset.tla`)**: `kboot_mesh::kmq_http_produce_async` (`kboot_mesh.k:1623`) and `kboot_mesh::kmq_http_poll_async` (`kboot_mesh.k:1649`) pair with `kboot_mesh::stream_consume_atomic` (`kboot_mesh.k:876`), which runs your domain handler and advances `_kboot_stream_offsets` inside the **same SQL transaction**—preventing both skipped messages and duplicate side effects on crash.

### 15.5 `WsHub` Generation Fencing (`WsHubLifecycle.tla`)

POSIX file descriptors are reused aggressively: when Client A's socket `fd = 17` closes, the kernel can hand `fd = 17` to Client B milliseconds later. If a background broadcast or tenant-revocation sweep closes `fd = 17` without checking identity, it **disconnects innocent Client B**.

`kboot_realtime::WsHub` stamps every subscription with a monotonic `conn_gen` (`kboot_realtime::ws_hub_subscribe_gen`, `kboot_realtime.k:1045`). Both `kboot_realtime::ws_hub_close_client_fenced(hub, sock, conn_gen)` (`kboot_realtime.k:1091`) and `kboot_realtime::ws_hub_revoke_tenant_actor` (`kboot_realtime.k:1267`) verify `(sock, conn_gen)` atomically before closing—making cross-client FD-reuse disconnects mathematically impossible (`WsHubLifecycle.tla`: `NoCrossClientFdClose`, `NoBroadcastToClosedSocket`).

---

Next: **[Part V · Formal Verification Forensics & Production Engineering →](part5-formal-verification-production.md)**
