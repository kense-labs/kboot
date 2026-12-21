# `kboot-orm`: Dual-Engine Pool, 64-Slot LRU Cache & `@Table` Models

> **Package**: `packages/kboot-orm/kboot_orm.k` (4,330 LOC, 100% Pure K)  
> **Role**: Unified `Db` abstraction over native SQLite WAL (64-slot FNV-1a LRU prepared-statement cache, 659k ops/s hot queries) and pure-K PostgreSQL Wire Protocol v3 (SCRAM-SHA-256 + `?` -> `$1..$N` translation).

## 1. Connection & Compile-Time Model API Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `@Table` / `@PrimaryKey` / `@Column` / `@Indexed` | Model decorators in `kboot_models::*` | Compiled to DDL by `create_table_sql<T>` / `create_indexes_sql<T>` |
| `db_open_sqlite` | `db_open_sqlite(path, readonly = false) -> Db, DomainError` | Opens SQLite with WAL, foreign keys, `busy_timeout=5000`, and 64-slot LRU cache |
| `db_open_postgres` | `db_open_postgres(host, port, user, pass, db) -> Db, DomainError` | Opens pure-K PostgreSQL v3 connection (SCRAM-SHA-256 auth) |
| `db_open_url` | `db_open_url(url) -> Db, DomainError` | Dispatches `postgres://` vs SQLite path automatically |
| `db_close` | `db_close(db&)` | Closes handle and frees all 64 cached prepared statements |
| `db_exec` / `db.exec` | `exec(db, sql) -> DomainError` | Executes DDL / non-query SQL with busy retries |
| `db_prepare` / `db_prepare_fast` | `db_prepare(db, sql) -> u64, DomainError` | Standalone statement (caller finalizes) vs 64-slot LRU cached statement (reset only!) |
| `db_cache_hits` / `db_cache_misses` | `db_cache_hits(db) -> i64` | Prepared-statement LRU cache telemetry |
| `auto_migrate_models` / `models_manifest_json` | `auto_migrate_models(db) -> i64, DomainError` | Creates all `kboot_models::*` tables & indexes at boot |
| `query_as<T>` / `query_one_as<T>` / `insert_batch<T>` | Compile-time SQL row mapping & batch insert | Zero-reflection column-name mapping into any flat projection struct + single-statement atomic batch insert |
| `pg_async_pool_open` / `pg_async_pool_acquire` / `PgAsyncLease` | Cancel-safe async PostgreSQL pool (`using var`) | Generation-fenced, bounded-capacity async PG pool with `defer` cancel rollback (`PgAsyncPool.tla`) |
| `lock_acquire_guard` / `DistributedLockGuard` | `using var lk = lock_acquire_guard(...)` | Deterministic fenced distributed lock release via `dispose()` |

## 2. Declarative Model Example

```k
@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false) id: u8[..63] = "",
    @Indexed @Column("customer_email", "TEXT", false) customer_email: u8[..127] = "",
    @Column("amount_cents", "INTEGER", false) amount_cents: i64 = 0,
    @Column("version", "INTEGER", false) version: i64 = 1,
    @Column("updated_at_ms", "INTEGER", false) updated_at_ms: i64 = 0,
}
```

- Prefer `using var db = kboot_orm::db_open_using(...)`, `using var tx = kboot_orm::tx_guard_begin(db)`, and `using var st = kboot_orm::db_stmt_using(db, sql)` for deterministic LIFO cleanup across early returns and `async` task cancellations. Never finalize statements obtained via `db_prepare_fast`.
- **PostgreSQL `SSLRequest` + Pure-K TLS 1.3 (`PgTlsConn`)**: Use `pg_connect_tls_async(..., PG_SSL_REQUIRE, ca_der, ...)` and `pg_tls_exec_simple_async` for fail-closed cloud PostgreSQL 16 encryption (`specs/tla/PgTlsHandshake.tla`).

- Next: [CRUD, QueryBuilder, Migrations & Backup](kboot-orm-crud.html) · Textbook: [Chapter 4](../tutorial/ch04-orm-transactions.html)
