# Chapter 4: ORM Engine, Checksummed Migrations, CAS, Outbox & Distributed Locks

> **Goals**: Master `kboot-orm` (4,330 lines of Pure K) — unified SQLite WAL (64-slot LRU prepared-statement cache) and pure-K PostgreSQL v3 (SCRAM-SHA-256), compile-time CRUD, injection-safe `QueryBuilder`, checksummed migrations & online backups, `OutboxRelay`, TTL cache, and fenced `DistributedLock`.

## 4.1 Unified `Db` Handle: SQLite Locally, PostgreSQL in Production

```k
// ":memory:" / "orders.db" -> SQLite WAL (64-slot LRU cache, 659k ops/s hot queries)
// "postgres://app:secret@127.0.0.1:5432/billing" -> Pure-K PostgreSQL v3 SCRAM-SHA-256
using var db = kboot_orm::db_open_using(app.db_path[..]);
if db.handle == 0 { exit(1); }
// Or native non-blocking async PostgreSQL v3 SCRAM-SHA-256:
// using var pg = await kboot_orm::pg_connect_scram_only_async("127.0.0.1", 5432, "app", "secret", "billing", 5000);
assert(kboot::bootstrap_app(db).is_ok());
```

## 4.2 Compile-Time CRUD & Injection-Safe `QueryBuilder`

```k
var qb = QueryBuilder { .. };
var rows_json: u8[>..] = [];
let n, err = qb
    .from("orders")
    .select("id, customer_email, amount_cents, status")
    .where_eq_if(status_filter.len > 0, "status", status_filter)
    .where_int_if(min_cents > 0, "amount_cents", ">=", min_cents)
    .where_in("status", "created,paid")
    .order_desc("amount_cents")
    .paginate_json(db, page, per_page, rows_json);
```

`qb_validate` enforces identifier and operator whitelists before building parameterized SQL, while `insert_model`, `upsert_model`, `update_model`, `find_by_id`, `find_by_id_json`, `delete_by_id`, and `paginate_model_json` derive every column from `@Table` / `@Column` at compile time.

## 4.3 Checksummed Migrations, Savepoints & Online Backups

```k
let applied, em = kboot_orm::run_migration_checked(
    db, "20260401_001", "add_refund_reason",
    "ALTER TABLE orders ADD COLUMN refund_reason TEXT NOT NULL DEFAULT '';",
    "sha256:9f86d081884c7d659a2feaa0c55ad015"
);
assert(kboot_orm::db_backup_to_file(db, "/var/backups/orders.db").is_ok());
```

If an already-applied migration's checksum changes, `run_migration_checked` fails immediately to prevent silent schema drift. For partial rollback inside a transaction, combine `db_savepoint`, `db_rollback_to`, and `db_release_savepoint`.

## 4.4 Transactional Outbox Relay (`OutboxRelay.tla`)

```k
var ev = kboot_orm::ClaimedOutboxEvent { .. };
var payload: u8[>..] = [];
let has_ev, e_claim = kboot_orm::outbox_claim_next_bounded(
    db, kboot_ddd::now_ms(), 30000, 5, ev, payload
);
if has_ev && e_claim.is_ok() {
    if deliver_downstream(ev.id[..], ev.event_type[..], payload[..]) {
        let _ = kboot_orm::outbox_mark_published(db, ev); // fenced by lease_epoch
    } else {
        let _ = kboot_orm::outbox_mark_failed(db, ev, 5, kboot_ddd::now_ms(), 1000);
    }
}
```

## 4.5 Embedded TTL Cache & Fenced `DistributedLock` (`DistributedLock.tla`)

```k
let now = kboot_ddd::now_ms();
let _ = kboot_orm::cache_put(db, "tenant:acme:plan", "enterprise", 60000, now);
let hits, _ = kboot_orm::cache_increment(db, "quota:acme:202604", 1, 86400000, now);

let err = db.with_lock("reconcile:daily", 15000, now) {
    run_daily_reconciliation(db)
};
```

For long-running critical sections, acquire with `lock_acquire`, renew with `lock_renew`, and verify `lock_fence_check(db, lock, now_ms)` before writing external side effects.

## 4.6 Exercises

1. Study [examples/saas_console/tests/test_saas_console.k](../../examples/saas_console/tests/test_saas_console.k.html) and verify tamper detection in `run_migration_checked` and `409 Conflict` on stale `db_cas_version`.
2. Benchmark 100 sequential `find_by_id_json` calls and inspect `db_cache_hits(db)` vs `db_cache_misses(db)`.

- Previous: [Chapter 3 · DDD Modeling](ch03-ddd-modeling.html)
- Next: [Chapter 5 · Config, Logs & Prometheus](ch05-config-observability.html)
- Reference: [kboot-orm Pool & LRU](../packages/kboot-orm.html) · [Transactions & Outbox](../packages/kboot-orm-transactions.html) · [Cache & Locks](../packages/kboot-orm-cache-lock.html)
