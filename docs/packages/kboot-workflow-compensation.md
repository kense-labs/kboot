# `kboot-workflow`: Idempotent Reverse-Order Saga Compensation

> **Source**: `packages/kboot-workflow/kboot_workflow.k` (L124–L188, L645–L681)  
> **Role**: Guarantees multi-step distributed transactions roll back in strict reverse order with at-most-once compensation even across mid-compensation crashes.

## 1. Compensation API Reference

| API | Signature | Semantics |
| :--- | :--- | :--- |
| `wf_is_step_compensated` | `wf_is_step_compensated(db, wf_id, step_key) -> i32` | `1` = already compensated, `0` = not yet compensated, `-1` = step missing |
| `wf_mark_compensated` / `wf.compensate` | `wf_mark_compensated(db, wf_id, step_key) -> bool` | Atomically marks step `'compensated'` (`true` once; `false` on duplicate) |

```k
if fx_out.len > 0 && kboot_workflow::wf_is_step_compensated(db, wf_id, "lock_fx_rate") == 0 {
    release_fx_quote(ctx, fx_out);
    let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "lock_fx_rate");
}
if hold_out.len > 0 && kboot_workflow::wf_is_step_compensated(db, wf_id, "hold_balance") == 0 {
    release_merchant_hold(ctx, hold_out);
    let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "hold_balance");
}
```

- Previous: [Atomic Signals & Sleep](kboot-workflow-signals-saga.html) · Example: [examples/payout_saga/](../../examples/payout_saga/tests/test_payout_saga.k.html)
