# Chapter 17 · Memoized Workflows, 6-Step Atomic Signals, Sagas & AI Budget Guards

Long-running business processes (KYC approvals, multi-bank payouts, autonomous AI agent graphs) span minutes to weeks—outliving individual pod lifetimes and OS restarts. `kboot-workflow` turns crash-prone multi-step orchestration into deterministic, replayable K functions backed by SQLite/PostgreSQL ACID write locks.

---

## 17.1 Memoized Step Checkpointing (`wf_step`)

Every call to `kboot_workflow::wf_step(db, workflow_id, step_key, body)` (`packages/kboot-workflow/kboot_workflow.k:141`) checks `_kboot_workflow_steps(workflow_id, step_key)` before executing `body`:
- **First execution**: Runs `body`, atomically persists the serialized JSON result under `(workflow_id, step_key, status = 'completed')`, and returns it.
- **Replay after crash/restart**: Reads the stored JSON checkpoint and **skips `body` completely**, guaranteeing external payment charges, ledger posts, and notification emails execute at most once.

---

## 17.2 Closing the Lost-Wakeup Race: 6-Step `BEGIN IMMEDIATE` Protocol (`WorkflowSignal.tla`)

Across two concurrent OS processes (Process 1 running the workflow, Process 2 handling an inbound webhook), a check-then-park signal protocol always loses wakeups:

```
Process 1 (Workflow)                        Process 2 (Webhook)
  SELECT signal -> 0 rows
                                              INSERT signal (consumed=0)
                                              SELECT workflow -> 'running' (not waiting -> skips wake!)
  UPDATE workflow SET status='waiting_signal'
  [Workflow sleeps FOREVER despite signal already sitting in the table!]
```

`kboot_workflow::wf_wait_signal_checked` (`kboot_workflow.k:254-345`) serializes both writers via SQLite/PG write-lock acquisition (`db_begin` / `BEGIN IMMEDIATE`) and executes six ordered steps inside **one atomic transaction**:
1. **Compensation guard**: Checks `wf_is_step_compensated`—refuses to re-run a signal step already rolled back by Saga compensation (`wf_step_compensated`).
2. **Memoized replay**: Checks `wf_load_step`—if this step already consumed its signal in an earlier run, rolls back the read tx and returns the persisted payload immediately.
3. **Terminal immutability**: Reads `_kboot_workflows.status`—rejects signal consumption if the workflow is already `'completed'` or `'failed'` (`wf_already_terminal`).
4. **FIFO signal lookup**: `SELECT id, payload_json FROM _kboot_workflow_signals WHERE workflow_id = ? AND signal_name = ? AND consumed = 0 ORDER BY created_at_ms ASC LIMIT 1`.
5. **Fenced CAS consume + wake**: If a row exists, executes `UPDATE _kboot_workflow_signals SET consumed = 1 WHERE id = ? AND consumed = 0`, verifies `sqlite_changes == 1`, persists the step checkpoint (`wf_save_step`), and updates `_kboot_workflows` to `status = 'running'`.
6. **Atomic park**: Only if **zero** unconsumed rows exist does the same transaction set `status = 'waiting_signal', waiting_signal = ?` before committing.

Async callers use `await kboot_workflow::wf_wait_signal_async(...)` (`kboot_workflow.k:1190`) to yield cooperatively between polls without blocking OS threads (`WorkflowSignal.tla`: `NoLostWakeup`, `ExactlyOnceSignalConsume`).

---

## 17.3 Idempotent Reverse Saga Compensation & AI Budget Ceilings (`WorkflowBudgetCancel.tla`)

When Step 3 fails after Steps 1 (`reserve_inventory`) and 2 (`charge_card`) already committed externally, compensations execute in reverse order (`2 -> 1`), each gated by `kboot_workflow::wf_mark_compensated` (`kboot_workflow.k:173`):

```k
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "charge_card") {
    let _ = refund_card_payment(payment_id[..]);
}
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "reserve_inventory") {
    let _ = release_inventory_hold(hold_id[..]);
}
```

If the process crashes between the two compensations, restart replays only the uncompensated step—never double-refunding a customer.

For autonomous AI agent workflows prone to runaway tool-call loops, `kboot_workflow::wf_budget_charge(db, workflow_id, step_key, units, max_budget)` (`kboot_workflow.k:755`) enforces an atomic, replay-idempotent per-workflow spending ceiling, while `using var run = kboot_workflow::WorkflowRunGuard` (`kboot_workflow.k:1150`) transitions cancelled runs deterministically to `'cancelled'` (`WorkflowBudgetCancel.tla`: `BudgetCeilingNeverExceeded`, `IdempotentStepCharge`).

---

Next: **[Chapter 18 · Dual-Epoch Breakers, 64B Token Buckets, Idempotency & `WsHub` FD Fencing →](ch18-mesh-breakers-bulkheads-realtime.md)**
