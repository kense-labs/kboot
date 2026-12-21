# `kboot-orm`: Transactions, Savepoints, CAS Optimistic Locking & Outbox Relay

> **Source**: `packages/kboot-orm/kboot_orm.k` (L1205–L1337, L1869–L1880, L2097–L2370)  
> **Formal Proofs**: `specs/tla/OptimisticLock.tla` · `specs/tla/OutboxRelay.tla`

## 1. Transaction, Savepoint & CAS API

| API | Signature | Semantics |
| :--- | :--- | :--- |
| `db.transaction()` | `transaction<Body>(db) -> DomainError` | Commits if trailing block returns `ok_err()`, rolls back otherwise (never use `return` inside block!) |
| `db_begin` / `db_commit` / `db_rollback` | Explicit transaction control | Low-level primitives |
| `db_savepoint` / `db_rollback_to` / `db_release_savepoint` | Nested savepoints | Partial rollback inside an active transaction |
| `db_cas_version` | `db_cas_version(db, table, meta&) -> DomainError` | Atomic `UPDATE <table> SET version=?, updated_at_ms=? WHERE id=? AND version=?`; returns `409 Concurrency` on mismatch |
| `pg_params_push` / `pg_exec_params_async` / `pg_tls_exec_params_async` | `pg_exec_params_async(conn, sql, packed_params, rows&, timeout_ms) -> i64` | SQL-injection-proof PostgreSQL v3 Extended Query (`Parse`+`Bind`+`Execute`+`Sync`) for arbitrary-length params over async TCP or TLS 1.3 |
| `PgAsyncTxGuard` (`pg_async_tx_begin` / `commit` / `rollback` / `pg_async_lease_apply_tx`) | `using var tx = await pg_async_tx_begin(conn);` | Cancel-safe async PG transaction RAII guard: auto-rollbacks on drop/cancel and evicts dirty pooled sockets (`PgAsyncTxGuard.tla`) |

**CAS Contract**: Table must have `(id, version, updated_at_ms)`, call `meta.touch()` before `db_cas_version`, and inside explicit transactions call `meta.mark_persisted()` only after commit succeeds.

## 2. Transactional Outbox Relay API

| API | Signature | Semantics |
| :--- | :--- | :--- |
| `flush_uow_outbox` | `flush_uow_outbox(db, uow) -> i64, DomainError` | Inserts UoW events into `_kboot_outbox` inside the same ACID transaction |
| `outbox_claim_next_bounded` | `outbox_claim_next_bounded(db, now_ms, lease_ms, max_attempts, ev&, pay&) -> bool, DomainError` | Atomically claims next due event with monotonic `lease_epoch` |
| `outbox_mark_published` | `outbox_mark_published(db, ev) -> bool, DomainError` | Fenced completion — rejects stale zombie relays |
| `outbox_mark_failed` | `outbox_mark_failed(db, ev, max_attempts, now_ms, backoff_ms) -> bool, DomainError` | Exponential backoff or `'dead'` letter after `max_attempts` |
| `outbox_reclaim_expired_with_max` / `outbox_count_status` | Lease recovery & queue depth telemetry | Automated by `kboot::maintenance_tick` |

- Previous: [CRUD & Migrations](kboot-orm-crud.html) · Next: [TTL Cache & Fenced Locks](kboot-orm-cache-lock.html)
