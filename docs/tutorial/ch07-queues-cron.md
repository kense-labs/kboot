# Chapter 7: Durable Queues, Lease Fencing, Job Chains, Batches & Cron

> **Goals**: Master `kboot-queue` — atomic transactional `@Job` + `enqueue_unique`, `lease_epoch` fencing against zombie workers (`JobQueueLease.tla`), `enqueue_chain_next` cascades & DLQ replay (`JobChainHandoff.tla`), batches, and cluster-safe `@Scheduled` Cron jobs.

## 7.1 Transactional `@Job` + `enqueue_unique`

Because `_kboot_jobs` lives inside the same SQLite/PostgreSQL database as your business tables, writing an `Order` and calling `enqueue_unique` inside one `db.transaction()` guarantees zero lost jobs and zero phantom jobs on rollback:

```k
@Job("billing", 3)
async fn kboot_jobs::send_receipt(db: Db, ctx: const AppCtx&, job: ClaimedJob, payload: const u8[:]) -> DomainError {
    let _ = db; let _ = job; let _ = payload;
    ctx.receipts_sent += 1;
    return kboot_ddd::ok_err();
}

// Idempotent enqueue: same (queue, idempotency_key) returns created=false with existing job_id
var jid: u8[>..] = [];
let created, err = kboot_queue::enqueue_unique(db, "billing", "send_receipt", pay[..], order.id[..], 0, 3, "", jid);
```

Status states in `_kboot_jobs`: `"pending"`, `"running"`, `"completed"`, `"failed"` (DLQ), and `"waiting_chain"`.

## 7.2 `lease_epoch` Fencing (`JobQueueLease.tla`)

Every `claim_next_with_lease` increments `lease_epoch`. Both `job_complete` and `job_fail` guard their SQL updates with `WHERE id = ? AND status = 'running' AND lease_epoch = ?`. If a stalled worker wakes up after its lease expired and another worker reclaimed the job, the stale worker's completion fails cleanly with `err_concurrency`.

```k
let ran, err = kboot_queue::run_worker_once(db, ctx, "billing", kboot_ddd::now_ms(), 30000);
```

## 7.3 Job Chains (`JobChainHandoff.tla`), DLQ Replay & `@Scheduled`

```k
var j1: u8[>..] = [];
var j2: u8[>..] = [];
assert(kboot_queue::enqueue(db, "etl", "fetch_csv", "{}", 0, 3, "", j1).is_ok());
assert(kboot_queue::enqueue_chain_next(db, j1[..], "etl", "import_rows", "{}", 3, j2).is_ok());

@Scheduled("*/5 * * * *", "reconcile_ledger")
async fn kboot_jobs::reconcile_ledger(db: Db, ctx: const AppCtx&, now_ms: i64) -> DomainError {
    let _ = db; let _ = ctx; let _ = now_ms;
    return kboot_ddd::ok_err();
}
```

When `j1` fails permanently, `cascade_fail_chain` marks downstream `j2` as `"failed"`. Calling `kboot_queue::job_replay_dead_letter(db, j1[..], now_ms)` restores the chain atomically so the entire pipeline reruns safely.

## 7.4 Exercises

1. Chain 3 jobs (`step1 -> step2 -> step3`), fail `step1` until DLQ, assert downstream jobs cascade to `"failed"`, then replay `step1` and verify all 3 complete.
2. Test `kboot_queue::cron_matches("0 9 * * 1-5", 0, 9, 6, 4, 1)` on weekday and weekend timestamps.

- Previous: [Chapter 6 · Realtime & Inertia v2](ch06-realtime-inertia.html)
- Next: [Chapter 8 · Memoized Workflows & Sagas](ch08-workflows-saga.html)
- Reference: [kboot-queue Core](../packages/kboot-queue.html) · [Chains & Batches](../packages/kboot-queue-chains-cron.html) · [DLQ & Cron](../packages/kboot-queue-dlq-cron.html)
