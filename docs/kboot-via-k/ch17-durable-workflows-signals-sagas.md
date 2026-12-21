# Chapter 17 · Memoized Workflows, 6-Step Atomic Signals, Sagas & AI Budget Guards

Long-running business processes (KYC approvals, cross-bank payouts, multi-step AI agent loops) span minutes to weeks—outliving individual pods and OS restarts. Implementing them safely on SQLite/PostgreSQL requires confronting two notoriously subtle database concurrency hazards: **`BEGIN DEFERRED` lock-escalation deadlocks** (where `busy_timeout` does NOT retry!) and **lost-wakeup signal races**. This chapter dissects how `kboot-workflow` solves both cleanly.

---

## 17.1 Why `BEGIN DEFERRED` Deadlocks Bypass `busy_timeout` — and Why `BEGIN IMMEDIATE` Fixes It

Many SQLite developers set `PRAGMA busy_timeout = 5000` and assume concurrent writers will peacefully wait up to 5 seconds. That assumption is **false** under default `BEGIN DEFERRED` transactions:

```
Connection A (BEGIN DEFERRED)              Connection B (BEGIN DEFERRED)
  SELECT ... (acquires SHARED read lock)     SELECT ... (acquires SHARED read lock)
  UPDATE ... (requests RESERVED write lock)  UPDATE ... (requests RESERVED write lock)
     │                                          │
     └─► SQLite detects mutual upgrade deadlock!
         Returns SQLITE_BUSY IMMEDIATELY (0 ms wait — busy_timeout is BYPASSED!)
```

When two connections both hold a `SHARED` read snapshot and attempt to upgrade to a write lock, waiting cannot resolve the deadlock (neither can commit without the other releasing its snapshot). SQLite therefore aborts immediately with `SQLITE_BUSY` regardless of `busy_timeout`.

**KBoot's Fix (`db_begin` -> `BEGIN IMMEDIATE`)**: Acquiring the `RESERVED` write lock *at transaction start* serializes contending writers cleanly through `busy_timeout` with zero upgrade deadlocks—and guarantees that the read-then-write check inside `wf_wait_signal_checked` sees a linearizable, strictly latest snapshot!

---

## 17.2 Memoized Checkpointing (`wf_step`) & Complete Payout Saga Walkthrough

Every call to `kboot_workflow::wf_step(db, workflow_id, step_key, body)` (`packages/kboot-workflow/kboot_workflow.k:141`) checks `_kboot_workflow_steps(workflow_id, step_key)` before invoking `body`:
- **First run**: Executes `body`, atomically writes the JSON output under `(workflow_id, step_key, status = 'completed')`, and returns it.
- **Crash recovery replay**: Reads the stored JSON checkpoint and **skips `body` completely**, guaranteeing external card charges and ledger entries execute at most once.

```k
// Durable Payout Saga: survives restarts at any step + idempotent reverse compensation
let wf_id, serr = kboot_workflow::wf_start(db, "payout.disburse", org_id[..], payload_json[..]);
if !serr.is_ok() { return serr; }

using var run = kboot_workflow::WorkflowRunGuard { db: db, workflow_id: wf_id, active: true };

// Step 1: Reserve balance (memoized)
var hold_json: u8[>..] = [];
let e1 = kboot_workflow::wf_step(db, wf_id[..], "reserve_funds", hold_json) {
    return reserve_merchant_funds(db, order_id[..]);
};
if !e1.is_ok() { return e1; }

// Step 2: Wait asynchronously for external KYC / compliance webhook signal (zero lost wakeups!)
var sig_payload: u8[>..] = [];
let got_sig, e2 = await kboot_workflow::wf_wait_signal_async(db, wf_id[..], "kyc.approved", sig_payload, 30000);
if !got_sig || !e2.is_ok() {
    // Reverse Saga compensation — safe to re-run even after mid-compensation crash!
    if kboot_workflow::wf_mark_compensated(db, wf_id[..], "reserve_funds") {
        let _ = release_merchant_funds(db, order_id[..]);
    }
    return e2;
}

// Step 3: Disburse bank transfer (memoized) & mark workflow terminal
let _ = kboot_workflow::wf_complete(db, wf_id[..], "{\"status\":\"disbursed\"}");
run.active = false;
```

---

## 17.3 Closing the Lost-Wakeup Race: 6-Step Atomic Signal Protocol (`WorkflowSignal.tla`)

Across two concurrent OS processes (Process 1 running the workflow, Process 2 handling an inbound webhook), a naive check-then-park protocol always loses wakeups:
1. Workflow checks `_kboot_workflow_signals` -> sees 0 rows.
2. Webhook inserts signal, inspects `_kboot_workflows.status` -> sees `'running'` (not `'waiting_signal'`), skips wakeup.
3. Workflow sets `status = 'waiting_signal'` and sleeps **forever**.

`kboot_workflow::wf_wait_signal_checked` (`kboot_workflow.k:254-345`) executes six ordered checks inside **one `BEGIN IMMEDIATE` write transaction**:
1. **Compensation guard**: `wf_is_step_compensated` rejects re-running a step already compensated by a Saga rollback (`wf_step_compensated`).
2. **Memoized replay**: `wf_load_step` returns the saved payload immediately if this step already consumed its signal in an earlier run.
3. **Terminal immutability**: Reads `_kboot_workflows.status`; refuses to consume signals on `'completed'` or `'failed'` workflows (`wf_already_terminal`).
4. **FIFO signal lookup**: Queries oldest unconsumed row (`SELECT id, payload_json FROM _kboot_workflow_signals WHERE workflow_id = ? AND signal_name = ? AND consumed = 0 ORDER BY created_at_ms ASC LIMIT 1`).
5. **Fenced CAS consume + wake**: Executes `UPDATE _kboot_workflow_signals SET consumed = 1 WHERE id = ? AND consumed = 0`, checks `sqlite_changes == 1`, saves step checkpoint (`wf_save_step`), and updates `_kboot_workflows` to `'running'`.
6. **Atomic park**: Only if **zero** unconsumed signals exist does the same transaction flip `status = 'waiting_signal', waiting_signal = ?` before committing (`WorkflowSignal.tla`: `NoLostWakeup`, `ExactlyOnceSignalConsume`).

---

## 17.4 AI / Agent Budget Ceiling & Cancel Safety (`WorkflowBudgetCancel.tla`)

Autonomous AI agent workflows risk runaway LLM retry loops that burn thousands of dollars in minutes. `kboot_workflow::wf_budget_charge(db, workflow_id, step_key, units, max_budget)` (`kboot_workflow.k:755`) charges budget atomically keyed by `step_key` (idempotent on replay) and fails closed the instant `spent + units > max_budget`, while `WorkflowRunGuard.dispose()` transitions cancelled runs to `'cancelled'` deterministically (`BudgetCeilingNeverExceeded`, `IdempotentStepCharge`).

---

Next: **[Chapter 18 · Dual-Epoch Breakers, 64B Token Buckets, Idempotency & `WsHub` FD Fencing →](ch18-mesh-breakers-bulkheads-realtime.md)**
