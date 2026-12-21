# Part III · Strategic DDD, CQRS Bus & Dual-Engine Persistence

> **First Principle**: Controllers translate bytes into typed intent and never touch SQL; aggregates protect invariants in pure value types; transactions commit business state and outbox events in the same atomic write; and connection pools treat every dirty or cancelled session as poisoned until proven scrubbed.

---

## Chapter 9 · 4-Layer DDD, Compile-Time CQRS & Transactional Outbox

### 9.1 Why Controllers Must Never Touch SQL

Putting `db.insert(...)` inside an `@Post` handler couples transport framing, input validation, business invariants, and transaction boundaries into one untestable function. KBoot enforces a strict 4-layer architecture (checked automatically by `kboot audit`):

```
HTTP / WS / Cron / CLI
        │  bind_and_validate (422 ProblemDetail)
        ▼
  Transport Layer (kboot_routes::*)        ← zero SQL, zero business rules
        │  await kboot_ddd::dispatch_command / dispatch_query
        ▼
  Application Layer (kboot_commands::*, kboot_queries::*)
        │  opens using TxGuard / PgAsyncTxGuard, loads/saves via Repository
        ▼
  Domain Layer (kboot_models::*)           ← pure structs: Money, AggregateMeta, invariants
        │
        ▼
  Infrastructure Layer (kboot_orm::*)      ← SQLite3 WAL / PG16 v3 wire, Outbox, Locks
```

### 9.2 Zero-Allocation Compile-Time CQRS Bus

Unlike reflection-based mediator frameworks that register handler maps at startup and box commands on the heap, `kboot_ddd::dispatch_command` (`kboot_ddd.k:809`) and `kboot_ddd::dispatch_query` (`kboot_ddd.k:814`) resolve `@Command("orders.create")` → `@CommandHandler("orders.create")` at **compile time** via `const for` over `kboot_commands::*` and `kboot_queries::*`:

```k
@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email email: u8[..127] = "",
    @Range(1, 100000000) amount_cents: i64 = 0,
}

@CommandHandler("orders.create")
async fn kboot_commands::create_order(
    ctx: const AppCtx&,
    cmd: CreateOrderCmd
) -> OrderView, kboot_ddd::DomainError {
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    var uow = kboot_ddd::UnitOfWork { .. };
    let _ = kboot_ddd::uow_begin(uow);
    // 1. Mutate aggregate + stage domain events into uow
    // 2. Persist aggregate + flush outbox in the SAME SQL transaction
    let _, oe = kboot_orm::flush_uow_outbox(tx.db, uow);
    if !oe.is_ok() { return OrderView { .. }, oe; }
    let ce = kboot_orm::tx_guard_commit(tx);
    return to_view(cmd), ce;
}
```

Naming is enforced by `kboot audit`: commands use `dotted.snake_case` imperative verbs (`"orders.create"`), queries use read actions (`"orders.get"`), and domain events use past tense (`"orders.created"`).

### 9.3 Overflow-Safe `Money` & Optimistic Concurrency (`OptimisticLock.tla`)

- **`kboot_ddd::Money` (`kboot_ddd.k:425`)**: Represents currency in `i64` minor units (cents) plus a fixed `u8[..3]` ISO-4217 code. `kboot_ddd::money_add` and `kboot_ddd::money_sub` reject currency mismatches (`"USD" != "EUR"`) and check signed 64-bit overflow before returning `DomainError`—zero IEEE-754 floating-point drift.
- **`kboot_ddd::AggregateMeta` + `kboot_orm::db_cas_version` (`kboot_orm.k:1309`)**: Every aggregate embeds `version: i64`. Updates execute:
  ```sql
  UPDATE orders SET ..., version = version + 1
  WHERE id = ? AND version = ?
  ```
  If `sqlite_changes(db.handle) == 0`, another writer committed first; KBoot returns `DomainError` (`ERR_CONCURRENCY`, mapped automatically to HTTP `409 Conflict`). `OptimisticLock.tla` exhaustively proves `NoLostUpdate` and `MonotonicVersion`: two concurrent checkouts reading `version = 7` can never both succeed.

### 9.4 Transactional Outbox (`OutboxRelay.tla`)

**The Dual-Write Failure Mode**: Writing an order to SQL and then publishing an event to Kafka/KMQ/webhooks over HTTP creates an uncloseable crash window—either SQL commits and the broker publish crashes (lost event), or the publish succeeds and SQL rolls back (phantom event).

**KBoot's Atomic Guarantee**:
1. Inside the same `TxGuard` transaction, domain state is saved and `kboot_orm::flush_uow_outbox(tx.db, uow)` writes all staged `UnitOfWork` events into `_kboot_outbox` (`status = 'pending'`).
2. Only `kboot_orm::tx_guard_commit(tx)` makes both visible simultaneously.
3. A background relay claims rows with an atomic lease, delivers them to downstream consumers with idempotency keys, and marks `status = 'sent'`. `OutboxRelay.tla` proves `NoPhantomPublish` (uncommitted rows are never visible) and `EventuallyDelivered` (every committed event reaches `'sent'` under crash/restart).

---

## Chapter 10 · SQLite3 WAL Engine, 64-Slot LRU & Drift-Checked Migrations

### 10.1 Direct `extern "sqlite3"` & 256-Connection `DbPool`

`kboot-orm` calls `sqlite3_open_v2`, `sqlite3_prepare_v2`, `sqlite3_bind_*`, and `sqlite3_step` directly via K's zero-overhead C FFI—no CGo trampoline, no JNI bridge, no intermediate string allocations. Opening a file-backed `Db` automatically configures:
- `PRAGMA journal_mode = WAL;` (readers never block writers, writers never block readers)
- `PRAGMA synchronous = NORMAL;` (crash-safe in WAL mode without per-commit `fsync` stalls)
- `PRAGMA busy_timeout = 5000;` + explicit `SQLITE_BUSY` retry backoff on write contention
- `PRAGMA foreign_keys = ON;`

### 10.2 Why Prepared-Statement Caching Hits `4.08M qps`

Parsing SQL text and compiling SQLite bytecode (`sqlite3_prepare_v2`) costs 10–30× more CPU than stepping an already-compiled statement. Every `kboot_orm::Db` connection owns a **64-slot LRU prepared statement cache** keyed by `(sql_hash, sql_bytes)`:
- Cache hits call `sqlite3_reset` + `sqlite3_clear_bindings` and execute directly—allocating **0 heap bytes** and reaching `4.08M qps` on point lookups.
- Cache eviction calls `sqlite3_finalize` immediately on the evicted slot, guaranteeing bounded SQLite statement memory regardless of query diversity.
- Pool close iterates all slots and finalizes every handle cleanly.

### 10.3 Nested Savepoints (`NestedTxSavepoint.tla`)

Real services compose transactional helpers: an outer checkout transaction invokes a coupon redemption helper that may fail and fall back to full price without aborting the entire order. `kboot_orm::db_savepoint(db, name)` emits `SAVEPOINT sp_N`, `RELEASE SAVEPOINT sp_N`, or `ROLLBACK TO SAVEPOINT sp_N; RELEASE SAVEPOINT sp_N`. `NestedTxSavepoint.tla` proves `StrictLifoNesting` and `InnerRollbackPreservesOuter`: rolling back an inner savepoint reverts only inner writes while leaving the outer transaction's uncommitted state intact.

### 10.4 SHA-256 Drift-Checked Migrations & Expand-Contract Upgrades

Two distinct failure modes break production databases during deploys:
1. **Silent Migration Tampering (`MigrationLedger.tla`)**: Someone edits an already-applied `0002_orders.sql` file in Git. `kboot_orm::run_migration_checked` (`kboot_orm.k:1969`) computes the SHA-256 checksum and records it atomically in `_kboot_migration_checksums` inside the same transaction as the DDL. If a future boot sees a mismatched checksum—or a missing checksum for an applied version—it **fails closed** with `migration_checksum_drift` before serving a single request. Concurrent multi-pod startup is serialized by `using var mlock = kboot_orm::migration_lock_guard_acquire(...)`.
2. **Rolling Deploy Schema Skew (`UpgradeRollback.tla`)**: Dropping a column while v1 pods still serve traffic crashes v1 immediately. KBoot models online schema evolution as a 3-phase state machine (`expanding` → `verified` → `idle` via `kboot_orm::upgrade_contract`, or safe revert via `kboot_orm::upgrade_rollback_safe`). Pods check `kboot_orm::upgrade_check_reader_compat` on boot, guaranteeing every live reader remains compatible across rollouts and rollbacks.

---

## Chapter 11 · Pure-K PostgreSQL v3 Wire Driver, TLS 1.3 & Multi-Tenant RLS

### 11.1 Wire-Level Anatomy: Zero `libpq`, Pure-K Async Sockets

`kboot-orm` speaks the PostgreSQL v3.0 frontend/backend wire protocol directly over K's non-blocking async sockets—eliminating `libpq` dynamic library dependencies and blocking C calls that would stall the event loop.

```
Client (Pure K)                             PostgreSQL 16 Server
  │                                                   │
  ├── [00 00 00 08][04 D2 16 2F]  SSLRequest ────────►│  (8-byte fixed probe)
  │◄─ 'S' (0x53)  TLS accepted ───────────────────────┤  ('N' => abort if PG_SSL_REQUIRE!)
  │                                                   │
  │══════════ TLS 1.3 Handshake + SNI + Cert ═════════│  (PgTlsHandshake.tla)
  │                                                   │
  ├── StartupMessage (0x00030000, user, db) ─────────►│
  │◄─ AuthenticationSASL ("SCRAM-SHA-256") ───────────┤
  ├── SASLInitialResponse (client-first-bare) ───────►│
  │◄─ AuthenticationSASLContinue (salt, iter) ────────┤
  ├── SASLResponse (client-proof, PBKDF2-SHA256) ────►│
  │◄─ AuthenticationSASLFinal (ServerSignature) ──────┤  (mutual auth via ct_eq!)
  │◄─ ReadyForQuery ('I' idle) ───────────────────────┤
```

**Fail-Closed TLS Mode (`PgTlsHandshake.tla`)**: `kboot_orm::pg_connect_tls_async` (`kboot_orm.k:6773`) supports `PG_SSL_DISABLE`, `PG_SSL_PREFER`, and `PG_SSL_REQUIRE`. Under `PG_SSL_REQUIRE`:
- If the server replies `'N'` (downgrade attempt) or the TLS 1.3 handshake fails, the socket closes immediately and **no `StartupMessage` or SCRAM credential bytes are ever transmitted on the wire** (`NoCleartextOnRequire`).
- Server-signature verification during `AuthenticationSASLFinal` uses `checkfree fn ct_eq`, preventing MITM downgrade attacks even inside a compromised network segment.

### 11.2 Extended Query Pipeline (`pg_exec_params_async`)

String-interpolated SQL is the #1 root cause of SQL injection. `kboot_orm::pg_exec_params_async` (`kboot_orm.k:7015`) implements the full PostgreSQL Extended Query sub-protocol in a single pipelined write:
1. Build binary length-prefixed parameter payload via `kboot_orm::pg_params_push(packed, val)` (`kboot_orm.k:6959`)—parameter values travel as raw byte slices, **never parsed by PostgreSQL's SQL lexer**.
2. Send `Parse ('P')` + `Bind ('B')` + `Describe ('D')` + `Execute ('E')` + `Sync ('S')` in one flushed buffer (1 network RTT instead of 5).
3. Stream `ParseComplete`, `BindComplete`, `RowDescription`, `DataRow*`, `CommandComplete`, and `ReadyForQuery` asynchronously—automatically yielding to other tasks while waiting for PostgreSQL disk I/O.

### 11.3 Generation-Fenced `PgAsyncPool` & Cancel-Safe `PgAsyncTxGuard`

Async connection pools harbor two notorious production bugs:
1. **Stale Lease Double-Return (`PgAsyncPool.tla`)**: A caller times out, another caller reuses the slot, and the first caller's late cleanup releases the second caller's live socket. `kboot_orm::PgAsyncPool` (`kboot_orm.k:6402`) stamps every checkout with a monotonic `slot_gen`. `pg_async_lease_release` checks `lease.slot_gen == slot.gen` under the pool mutex; mismatched releases are silently dropped (`NoDoubleReturn`, `NoCrossLeaseCorrupt`).
2. **Cancelled Transaction Pool Poisoning (`PgAsyncTxGuard.tla`)**: Suppose a handler executes `BEGIN` and `INSERT`, then hits `tasks::timeout` or client disconnect before `COMMIT`. Calling `ROLLBACK` inside a synchronous `dispose()` cannot `await` network I/O!
   - **How `kboot_orm::PgAsyncTxGuard` (`kboot_orm.k:7059`) solves it**:
     - Happy path: `await kboot_orm::pg_async_tx_commit(tx)` succeeds → marks `tx.active = false, tx.dirty = false`.
     - Explicit abort: `await kboot_orm::pg_async_tx_rollback(tx)` succeeds → marks `tx.active = false, tx.dirty = false`.
     - **Cancel / early-return unwind**: `PgAsyncTxGuard.dispose()` runs synchronously when the scope exits while `tx.active == true`. It sets `tx.dirty = true` and **poison-evicts the underlying socket** via `pg_async_lease_apply_tx(lease, tx)` instead of returning an in-transaction connection to the idle queue (`NoDirtySocketInIdlePool`, `CancelledTxAlwaysEvicted`). PostgreSQL immediately rolls back the aborted transaction upon TCP `FIN`.

### 11.4 Multi-Tenant `FORCE ROW LEVEL SECURITY` (`TenantPoolIsolation.tla`)

In multi-tenant SaaS (like Kense OS), a single missing `WHERE org_id = ?` clause in one query leaks cross-tenant data. KBoot enforces defense-in-depth at the PostgreSQL kernel level:
- `kboot_orm::db_pool_bind_tenant(conn, scope)` (`kboot_orm.k:4576`) validates `ProjectScope` and runs `SELECT set_config('app.org_id', $1, true), set_config('app.project_id', $2, true), set_config('app.actor_id', $3, true)` (transaction-local GUC).
- PostgreSQL tables declare `ENABLE ROW LEVEL SECURITY` + `FORCE ROW LEVEL SECURITY` policies reading `current_setting('app.org_id', true)`.
- On release, `kboot_orm::db_pool_reset_session` (`kboot_orm.k:4603`) rolls back any open transaction and clears all `app.*` GUCs (or runs `DISCARD ALL`). If reset fails for any reason, the connection is **closed and evicted**, never returned to idle (`TenantPoolIsolation.tla`: `NoCrossTenantLeak`).

---

## Chapter 12 · Distributed Locks, Quota Reservations & Layered L1+L2 Cache

### 12.1 Lease-Fenced `DistributedLock` (`DistributedLock.tla`)

A naive `SETNX` / `DELETE` distributed lock is broken under GC pauses or OS scheduling stalls: Process A's lock expires, Process B acquires it, and Process A wakes up and deletes Process B's lock.

`kboot_orm::lock_acquire` (`kboot_orm.k:4261`) and RAII `kboot_orm::lock_acquire_guard` (`kboot_orm.k:4330`) store `(name, owner_token, lease_epoch, expires_at_ms)` inside an atomic SQLite/PG row:
- Only an expired row can be stolen, and stealing **strictly increments `lease_epoch = lease_epoch + 1`**.
- `kboot_orm::lock_release` executes `DELETE FROM _kboot_locks WHERE name = ? AND owner_token = ? AND lease_epoch = ?`—Process A can **never** delete Process B's lock, and downstream writes can pass `lease_epoch` as a fencing token (`DistributedLock.tla`: `MutualExclusion`, `NoStaleOwnerRelease`).

### 12.2 Two-Phase `QuotaReservation` (`QuotaReservation.tla`)

Metering AI tokens, GPU seconds, or API billing units cannot wait until a 60-second request finishes—10 concurrent requests would all see `used = 0` and overspend the tenant's budget by 10×.

KBoot implements atomic **Reserve → Settle / Release** (`kboot_orm.k:5670-5850`):
1. `kboot_orm::quota_reserve(db, account_key, res_id, estimated_units, ttl_ms, now_ms)` atomically checks `used + reserved + estimated_units <= limit_units` and inserts a leased reservation row (idempotent by `res_id`).
2. When work completes, `kboot_orm::quota_settle(db, res_id, actual_units, now_ms)` converts the reservation into permanent `used += actual_units` and refunds any unused headroom (`estimated - actual`).
3. If work fails or cancels, `kboot_orm::quota_release` (or lease expiry reclamation) returns the reserved units cleanly. `QuotaReservation.tla` proves `BudgetNeverExceeded` and `ReservationConservation` across concurrent workers and retries.

### 12.3 Epoch-Fenced L1+L2 `LayeredCache` (`LayeredCacheInvalidation.tla`)

In-process L1 caches deliver nanosecond reads (`0` network RTT), but suffer from **zombie reads** after permission revocations or updates on another pod.

`kboot_realtime::LayeredCache` (`kboot_realtime.k:1316`) combines a 64-slot zero-heap fixed array L1 (`entries: L1CacheEntry[64]`) with Redis RESP2 L2:
- Every L1 slot records both `expires_at_ms` and the `cache_epoch` at which it was populated.
- `kboot_realtime::layered_cache_get` (`kboot_realtime.k:1356`) hits L1 **only** if `entry.epoch == cache.cache_epoch && entry.expires_at_ms > now_ms`; otherwise it evicts the slot and falls back to L2 Redis.
- `kboot_realtime::layered_cache_invalidate` deletes both L1 and L2 and optionally broadcasts the key over Redis Pub/Sub.
- On high-severity events (e.g., tenant suspension or `KPolicy` revocation), `kboot_realtime::layered_cache_bump_epoch(cache)` (`kboot_realtime.k:1415`) increments `cache_epoch` in **O(1) time (1 integer increment)**, instantaneously invalidating all 64 L1 entries without scanning or locking (`LayeredCacheInvalidation.tla`: `NoStaleReadAfterInvalidate`, `NoRevokedEntryServedFromL1`).

---

Next: **[Part IV · Durable Queues, Saga Workflows & Resilient Mesh →](part4-queues-workflows-mesh.md)**
