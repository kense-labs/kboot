# `kboot-queue`: Exponential Backoff, Dead-Letter Replay & `@Scheduled` Cron

> **Source**: `packages/kboot-queue/kboot_queue.k` (L539–L947)  
> **Role**: Fenced failure retries with exponential backoff, atomic DLQ replay (with chain cascade restore), and cluster-deduplicated 5-field UTC Cron scheduling.

## 1. Backoff, DLQ & Cron API Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `job_fail` / `job.fail` | `job_fail(db, job, reason, base_backoff_ms) -> bool, DomainError` | Re-queues with exponential delay while `attempts < max_retries`; moves to `"failed"` DLQ (and cascades chain) once exhausted |
| `job_replay_dead_letter` | `job_replay_dead_letter(db, job_id, now_ms) -> bool` | Resets DLQ job to `"pending"` (`attempts=0`) and restores downstream chain |
| `@Scheduled` | `@Scheduled("*/5 * * * *", "reconcile")` | Compile-time Cron registration in `kboot_jobs::*` |
| `cron_matches` / `utc_parts_from_ms` | `cron_matches(expr, min, hr, dom, mon, dow) -> bool` | Pure-K 5-field Cron matcher (`*`, `*/N`, `a-b`, `a,b`) |
| `schedule_register` / `schedule_claim_due` | `schedule_claim_due(db, name, now_ms, next_ms) -> bool` | Conditional DB update ensures cluster-wide single execution per window |
| `tick_scheduled_jobs<Ctx>` / `jobs_manifest_json` | Runtime ticker & compile-time manifest | Invoked automatically by `kboot::run_app_tick` |

- Previous: [Job Chains & Batches](kboot-queue-chains-cron.html) · Textbook: [Chapter 7](../tutorial/ch07-queues-cron.html)
