# `kboot-queue`: `@Job`, Idempotent `enqueue_unique` & `lease_epoch` Fencing

> **Package**: `packages/kboot-queue/kboot_queue.k` (954 LOC, 100% Pure K)  
> **Formal Proof**: `specs/tla/JobQueueLease.tla` (`SingleActiveLease`, `NoStaleComplete`, `NoLostJob`)  
> **Role**: ACID-transactional persistent job queue running inside your SQLite WAL or PostgreSQL database with monotonic `lease_epoch` fencing against zombie workers.

## 1. Core Queue API Reference

States in `_kboot_jobs`: `"pending"`, `"running"`, `"completed"`, `"failed"`, `"waiting_chain"`.

| API | Signature | Guarantee |
| :--- | :--- | :--- |
| `@Job` | `@Job("default", 3)` on `kboot_jobs::*` | Compile-time job discovery by function leaf name |
| `enqueue` | `enqueue(db, queue, job_name, payload, delay_ms, max_retries, batch_id, id_out&) -> DomainError` | Enqueue inside `db.transaction()` atomically with business writes |
| `enqueue_unique` | `enqueue_unique(db, queue, job_name, payload, idem_key, delay_ms, max_retries, batch_id, id_out&) -> bool, DomainError` | Deduplicates by `(queue, idempotency_key)`; returns `created=false` + existing ID on duplicate |
| `claim_next_with_lease` | `claim_next_with_lease(db, queue, now_ms, lease_ms, job_out&, pay_out&) -> bool, DomainError` | Atomically claims oldest due job and bumps `lease_epoch` & `attempts` |
| `reclaim_expired_leases` | `reclaim_expired_leases(db, queue, now_ms) -> i64, DomainError` | Reclaims crashed workers' expired leases |
| `job_complete` / `job.complete(db)` | `job_complete(db, job) -> DomainError` | Guarded by `WHERE id=? AND status='running' AND lease_epoch=?` — rejects stale workers (`409`) |
| `run_worker_once<Ctx>` | `run_worker_once(db, ctx&, queue, now_ms, lease_ms) -> bool, DomainError` | Reclaims leases, claims 1 job, dispatches `@Job`, and completes or fails with backoff |
| `WorkerPoolControl` / `run_worker_pool` / `run_worker_pool_async` | `using var ctrl = worker_pool_control_open(4); run_worker_pool(db, ctx, "default", ctrl)` | Bounded concurrent `task_scope()` worker pool with immediate stop-claim & zero-in-flight graceful drain (`AsyncWorkerPoolDrain.tla`) |
| `queue_count_status` | `queue_count_status(db, queue, status) -> i64` | Queue depth telemetry per status |

- Next: [Job Chains & Batches](kboot-queue-chains-cron.html) · [Backoff, DLQ & @Scheduled Cron](kboot-queue-dlq-cron.html)
