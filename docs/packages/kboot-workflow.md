# `kboot-workflow`: `@WorkflowDef`, Memoized `wf_step` & Deterministic Replay

> **Package**: `packages/kboot-workflow/kboot_workflow.k` (682 LOC, 100% Pure K)  
> **Role**: Embedded durable execution engine inside your application binary and DB — no external Temporal/Cadence cluster required.

## 1. Core Workflow & `WorkflowHandle` API Reference

| API | Signature | Semantics |
| :--- | :--- | :--- |
| `@WorkflowDef` | `@WorkflowDef("payout.disburse", 1)` on `kboot_workflows::*` | Compile-time workflow registration |
| `wf_start` | `wf_start(db, name, workspace_id, input_json, id_out&) -> DomainError` | Creates new `"running"` workflow instance |
| `wf_step<Body>` / `wf.step` | `wf_step(db, wf_id, step_key, out&) { o => bool } -> bool` | Memoizes step JSON in `_kboot_workflow_steps`; crash replays hit cache without re-running side effects |
| `wf_complete` / `wf_fail` / `wf_status` | Lifecycle transitions & status inspection | States: `"running"`, `"waiting_signal"`, `"sleeping"`, `"completed"`, `"failed"` |
| `dispatch_workflow<Ctx>` | `dispatch_workflow(db, ctx&, wf_id) -> bool, DomainError` | Dispatches `@WorkflowDef` handler deterministically |
| `wf_acquire_lease` / `wf_release_lease` | `wf_acquire_lease(db, wf_id, ttl, now, lease&) -> bool, DomainError` | Prevents concurrent replay of the same `workflow_id` across nodes |
| `workflows_manifest_json` | `workflows_manifest_json(out&)` | Exports compile-time workflow metadata JSON |

- Next: [Atomic Signals & Durable Sleep](kboot-workflow-signals-saga.html) · [Saga Compensation](kboot-workflow-compensation.html)
