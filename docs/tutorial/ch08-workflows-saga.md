# Chapter 8: Memoized Workflows, Zero-Lost-Wakeup Signals & Saga Compensation

> **Goals**: Build crash-resilient multi-step business orchestrations with `kboot-workflow` — memoized `wf_step`, atomic `wf_wait_signal_checked` + `wf_deliver_signal` (`WorkflowSignal.tla`), durable `wf_sleep`, and idempotent reverse-order Saga compensation.

## 8.1 Durable `@WorkflowDef` with Memoized `wf_step`

Unlike transient in-memory tasks, `kboot-workflow` persists every step result in `_kboot_workflow_steps`. On crash replay, `wf_step` returns the persisted JSON immediately without re-executing side effects:

```k
@WorkflowDef("payout.disburse", 1)
async fn kboot_workflows::disburse_payout(db: Db, ctx: const PayoutCtx&, wf_id: const u8[:]) -> DomainError {
    var hold_out: u8[>..] = [];
    let held_ok = kboot_workflow::wf_step(db, wf_id, "hold_balance", hold_out) { out =>
        reserve_balance(ctx, out)
    };
    if !held_ok { return kboot_workflow::wf_fail(db, wf_id, "hold_balance_failed"); }

    var sig_payload: u8[>..] = [];
    let got_sig, sig_err = kboot_workflow::wf_wait_signal_checked(db, wf_id, "wait_kyc", "kyc.decision", sig_payload);
    if !sig_err.is_ok() { return sig_err; }
    if !got_sig { return kboot_ddd::ok_err(); } // Atomically parked in waiting_signal

    if find(sig_payload, "\"approved\":false") >= 0 {
        if kboot_workflow::wf_is_step_compensated(db, wf_id, "hold_balance") == 0 {
            release_balance(ctx, hold_out[..]);
            let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "hold_balance");
        }
        return kboot_workflow::wf_fail(db, wf_id, "kyc_rejected");
    }
    return kboot_workflow::wf_complete(db, wf_id, "{\"disbursed\":true}");
}
```

## 8.2 Zero-Lost-Wakeup Signals (`WorkflowSignal.tla`) & Durable Sleep

`wf_wait_signal_checked` and `wf_deliver_signal` coordinate inside serialized DB transactions so whether the signal arrives **before** or **after** the workflow reaches the wait point, the signal is consumed at most once and the workflow never parks permanently.

For multi-day delays, use `wf_handle(wf_id).sleep(db, "cooling_period", duration_ms, now_ms)` and let `serve_app`'s maintenance tick invoke `wf_wake_due_sleepers`.

## 8.3 Exercises

1. Run `cd examples/payout_saga && k test --locked` and inspect [examples/payout_saga/tests/test_payout_saga.k](../../examples/payout_saga/tests/test_payout_saga.k.html).
2. Add a second memoized step `lock_fx_rate` after `hold_balance` and compensate both in strict reverse order when KYC rejects.

- Previous: [Chapter 7 · Durable Queues](ch07-queues-cron.html)
- Next: [Chapter 9 · Microservices Mesh & 5-Process Cluster](ch09-mesh-cluster.html)
- Reference: [kboot-workflow Core](../packages/kboot-workflow.html) · [Signals & Sleep](../packages/kboot-workflow-signals-saga.html) · [Saga Compensation](../packages/kboot-workflow-compensation.html)
