# `kboot-queue`: Parent-Child Job Chains & Batch Progress Tracking

> **Source**: `packages/kboot-queue/kboot_queue.k` (L153–L294, L445–L689)  
> **Formal Proof**: `specs/tla/JobChainHandoff.tla` (`AtomicChainHandoff`, `NoOrphanWaitingChain`, `CascadeRestore`)

## 1. Chain & Batch API Reference

| Function | Signature | Behavior |
| :--- | :--- | :--- |
| `enqueue_chain_next` | `enqueue_chain_next(db, parent_id, queue, job_name, payload, max_retries, child_out&) -> DomainError` | Creates downstream job in `"waiting_chain"` (or activates immediately if parent already completed) |
| `batch_create` | `batch_create(db, name, total_jobs, id_out&) -> DomainError` | Registers batch progress counter in `_kboot_job_batches` |
| `cascade_fail_chain` | `cascade_fail_chain(db, start_next_id) -> DomainError` | Marks all downstream waiting jobs `"failed"` when root enters DLQ |
| `cascade_restore_chain` | `cascade_restore_chain(db, start_next_id) -> DomainError` | Restores downstream chain to `"waiting_chain"` on `job_replay_dead_letter` |

When `parent` calls `job_complete`, parent becomes `"completed"` and its child flips from `"waiting_chain"` to `"pending"` inside a single ACID database transaction.

- Previous: [@Job & Lease Fencing](kboot-queue.html) · Next: [Backoff, DLQ & Cron](kboot-queue-dlq-cron.html)
