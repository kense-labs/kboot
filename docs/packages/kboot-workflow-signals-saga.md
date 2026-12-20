# `kboot-workflow`: Atomic Signals (`WorkflowSignal.tla`) & Durable Sleep

> **Source**: `packages/kboot-workflow/kboot_workflow.k` (L189–L527)  
> **Formal Proof**: `specs/tla/WorkflowSignal.tla` (`NoLostWakeup`, `SignalConsumedAtMostOnce`)

## 1. Signal & Sleep API Reference

| API | Signature | Concurrency Guarantee |
| :--- | :--- | :--- |
| `wf_deliver_signal` | `wf_deliver_signal(db, wf_id, signal_name, payload_json) -> DomainError` | Persists signal and atomically wakes `"waiting_signal"` workflow to `"running"` inside one transaction |
| `wf_wait_signal_checked` / `wf.wait_signal` | `wf_wait_signal_checked(db, wf_id, step_key, signal_name, pay&) -> bool, DomainError` | Atomically consumes buffered signal (memoized to `step_key`) or parks in `"waiting_signal"` — zero lost wakeups |
| `wf_sleep` / `wf.sleep` | `wf_sleep(db, wf_id, sleep_key, wake_at_ms, now_ms) -> bool` | Parks workflow in `"sleeping"` until `wake_at_ms` without holding any OS thread |
| `wf_wake_due_sleepers` | `wf_wake_due_sleepers(db, now_ms) -> i64` | Wakes all due sleepers (`kboot::maintenance_tick` calls this automatically) |

```k
var sig: u8[>..] = [];
let got, serr = kboot_workflow::wf_wait_signal_checked(db, wf_id, "wait_kyc", "kyc.decision", sig);
if !serr.is_ok() { return serr; }
if !got { return kboot_ddd::ok_err(); }
```

- Previous: [@WorkflowDef & wf_step](kboot-workflow.html) · Next: [Saga Compensation](kboot-workflow-compensation.html)
