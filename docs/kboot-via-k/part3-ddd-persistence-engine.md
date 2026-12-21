# Part III · Strategic DDD, CQRS Bus & Dual-Engine Persistence

Part II ended at the moment a validated `Request` reaches your handler. Part III follows the write and read paths down into the database kernel: how KBoot separates transport, application, domain, and persistence layers at compile time; how optimistic locking avoids a subtle rollback bug in explicit transactions; how the SQLite3 64-slot LRU prepared-statement cache hits `4.08M qps`; how the Pure-K PostgreSQL v3 driver pipelines Extended Query frames and evicts poisoned transactions on cancellation; and how distributed locks, quota reservations, and L1+L2 caches enforce linearizability across processes.

---

## Chapter 9 · 4-Layer DDD, Compile-Time CQRS & Transactional Outbox

### 9.1 Layer Boundaries Enforced by `kboot audit`

Calling `ctx.db.insert(...)` directly inside an `@Post` route couples HTTP parsing, authorization, business invariants, transaction boundaries, and schema columns in one function. Changing a database column breaks route tests; re-using the same write logic from a CLI job or WebSocket handler requires copy-pasting transaction code.

KBoot separates every service into four explicit layers—verified statically by `kboot audit`:

```
  Transport Layer       namespace kboot_routes::*
  (HTTP / WS / CLI)     Parses bytes via bind_and_validate, maps DomainError -> RFC 9457.
                        Zero SQL, zero Db/TxGuard imports, zero domain state mutation.
           │
           │ await kboot_ddd::dispatch_command<Out>(ctx, cmd)
           │ await kboot_ddd::dispatch_query<Out>(ctx, q)
           ▼
  Application Layer     namespace kboot_commands::*, namespace kboot_queries::*
  (Use Cases / CQRS)    Opens `using var tx = tx_guard_begin(ctx.db)`, coordinates
                        aggregates, repositories, queues, and UnitOfWork outbox flushes.
           │
           ▼
  Domain Layer          namespace kboot_models::*
  (Pure Invariants)     Fixed-cap value types (`Money`, `AggregateMeta`, `ProjectScope`).
                        Pure functions with zero I/O; testable in microseconds.
           │
           ▼
  Infrastructure Layer  kboot_orm::*, kboot_queue::*, kboot_realtime::*
  (Persistence / I/O)   SQLite3 WAL, Pure-K PG v3 wire driver, Outbox, Locks, Quotas.
```

### 9.2 Compile-Time CQRS Dispatch & Complete Write-Side Walkthrough

In reflection-based mediator libraries, registering handlers allocates a runtime `Map<TypeId, Box<dyn Handler>>`, boxes every command on the heap, and dispatches through a virtual table. In `kboot-ddd`, `kboot_ddd::dispatch_command` (`packages/kboot-ddd/kboot_ddd.k:809`) and `kboot_ddd::dispatch_query` (`kboot_ddd.k:814`) match `@Command("orders.create")` to `@CommandHandler("orders.create")` via `const for` over `namespace kboot_commands` and `namespace kboot_queries` at compile time—compiling down to a direct static call with zero boxing.

Below is a complete, production-grade write side combining checked `Money`, `AggregateMeta`, optimistic CAS, transactional `UnitOfWork` outbox flush, and `using var tx` rollback safety:

```k
@Command("orders.adjust_amount")
struct AdjustOrderAmountCmd {
    @Required id: u8[..63] = "",
    @Range(-10000000, 10000000) delta_cents: i64 = 0,
    expected_version: i64 = 0,
}

@CommandHandler("orders.adjust_amount")
async fn kboot_commands::adjust_order_amount(
    ctx: const AppCtx&,
    cmd: AdjustOrderAmountCmd
) -> kboot_models::Order, kboot_ddd::DomainError {
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    var uow = kboot_ddd::UnitOfWork { .. };
    let uerr = kboot_ddd::uow_begin(uow);
    if !uerr.is_ok() { return kboot_models::Order { .. }, uerr; }

    // 1. Reconstitute aggregate & verify caller's version expectation
    var meta = kboot_ddd::aggregate_reconstitute(cmd.id[..], cmd.expected_version, 0, 0, 0);
    let cur, ok_cur = kboot_ddd::money_new(loaded.amount_cents, "USD");
    let delta, ok_d = kboot_ddd::money_new(cmd.delta_cents, "USD");
    if !ok_cur || !ok_d {
        return kboot_models::Order { .. }, kboot_ddd::err_validation("money", "invalid currency");
    }
    let next_money, merr = kboot_ddd::money_add(cur, delta);
    if !merr.is_ok() { return kboot_models::Order { .. }, merr; } // Catches i64 overflow & currency mismatch

    // 2. Advance version (`meta.version = meta.loaded_version + 1`) and execute CAS update
    kboot_ddd::aggregate_touch(meta);
    let cas_err = kboot_orm::db_cas_version(tx.db, "orders", meta);
    if !cas_err.is_ok() { return kboot_models::Order { .. }, cas_err; } // HTTP 409 on stale version

    // 3. Flush domain events into `_kboot_outbox` inside the SAME SQL transaction
    let _, oerr = kboot_orm::flush_uow_outbox(tx.db, uow);
    if !oerr.is_ok() { return kboot_models::Order { .. }, oerr; }

    // 4. Commit atomically; only AFTER commit succeeds advance in-memory `meta.loaded_version`
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { return kboot_models::Order { .. }, cerr; }
    kboot_ddd::aggregate_mark_persisted(meta);
    return updated_order, kboot_ddd::ok_err();
}
```

### 9.3 The Subtle `loaded_version` Rollback Trap in `db_cas_version` (`OptimisticLock.tla`)

Examine lines `1309-1338` of `packages/kboot-orm/kboot_orm.k`:

```k
fn db_cas_version(db: const Db&, table: const u8[:], meta: kboot_ddd::AggregateMeta&) -> kboot_ddd::DomainError {
    if !is_safe_sql_ident(table) {
        return kboot_ddd::err_validation("table", "invalid SQL table identifier");
    }
    if meta.version <= meta.loaded_version {
        return kboot_ddd::err_invariant("version_not_incremented",
            "aggregate version must be touched before CAS persist");
    }
    var sql: u8[>..] = [];
    format(sql, "UPDATE ", table, " SET version = ?, updated_at_ms = ? WHERE id = ? AND version = ?");
    let stmt, err = db_prepare(db, sql[..]);
    if kboot_ddd::is_err(err) { return err; }
    let _ = sqlite_bind_int(stmt, 1, meta.version);
    let _ = sqlite_bind_int(stmt, 2, meta.updated_at_ms);
    let _ = sqlite_bind_text(stmt, 3, meta.id[..]);
    let _ = sqlite_bind_int(stmt, 4, meta.loaded_version);
    let rc = sqlite_step(stmt);
    sqlite_finalize(stmt);
    if rc != SQLITE_DONE { return kboot_ddd::err_infra("cas_update_failed", "optimistic lock CAS statement failed"); }
    if sqlite_changes(db.handle) == 0 {
        return kboot_ddd::err_concurrency("aggregate was modified concurrently (CAS version mismatch)");
    }
    // Critical: advance `loaded_version` immediately ONLY in autocommit mode!
    if orm_conn_active(db.handle) && orm_in_autocommit(db.handle) {
        kboot_ddd::aggregate_mark_persisted(meta);
    }
    return kboot_ddd::ok_err();
}
```

**Why is that `if orm_in_autocommit(db.handle)` check load-bearing?**
Suppose a transaction runs `db_cas_version(tx.db, "orders", meta)` (updating DB row from `v=1` to `v=2`), and then a subsequent step in the same transaction fails, causing `tx` to roll back. The database row reverts to `v=1`. If `db_cas_version` had eagerly overwritten `meta.loaded_version = 2` in memory before `COMMIT`, the caller's retry would believe the database holds `v=2`—either failing forever with phantom `409 Conflict` or hiding a lost update. By advancing `loaded_version` only on autocommit (or via explicit `aggregate_mark_persisted(meta)` after `tx_guard_commit`), `OptimisticLock.tla` preserves exact `loaded_version == persisted_version` across rollbacks and retries.

### 9.4 Transactional Outbox (`OutboxRelay.tla`)

Writing an aggregate to SQL and calling an external broker/webhook over HTTP are two separate failure domains:
- **Crash after SQL commit, before HTTP publish** -> permanent lost event.
- **HTTP publish succeeds, SQL transaction rolls back** -> phantom event observed by downstream billing/shipping services.

`kboot_orm::flush_uow_outbox(tx.db, uow)` (`kboot_orm.k:2099`) inserts staged `UnitOfWork` events into `_kboot_outbox(id, aggregate_id, event_type, payload_json, status, lease_until_ms, attempts)` inside the **exact same SQL transaction** as the aggregate write. Downstream relays claim `status = 'pending'` rows with a lease, deliver them carrying `id` as an `Idempotency-Key`, and transition them to `'sent'`. Uncommitted rows are invisible under snapshot isolation (`NoPhantomPublish`), and committed rows survive process crashes until marked `'sent'` (`EventuallyDelivered`).

---

## Chapter 10 · SQLite3 WAL Engine, 64-Slot LRU & Drift-Checked Migrations

### 10.1 Unified 256-Slot Connection Registry (`g_orm_pool`)

Both SQLite3 (`db_open_sqlite`) and synchronous PostgreSQL (`db_open_postgres`) share a fixed 256-slot registry (`g_orm_pool[256]` of `SqliteConnSlot`, `kboot_orm.k:1078-1132`) returning a lightweight 24-byte `Db { handle: u64, driver: u8[..15] }`:
- `handle == 0` represents a closed/invalid handle; valid handles are 1-based slot indices `(slot_idx + 1) as u64`.
- Direct `extern "sqlite3"` bindings call `sqlite3_open_v2`, `sqlite3_prepare_v2`, `sqlite3_bind_*`, and `sqlite3_step` without any C wrapper glue or CGo trampoline.
- Every file-backed SQLite connection initializes `PRAGMA journal_mode = WAL`, `PRAGMA synchronous = NORMAL`, `PRAGMA busy_timeout = 5000`, and `PRAGMA foreign_keys = ON`.

### 10.2 Inside the 64-Slot LRU Prepared Statement Cache (`4.08M qps`)

Compiling SQL text via `sqlite3_prepare_v2` lexes, parses, plans, and emits SQLite VDBE bytecode—costing ~2–6 microseconds per statement compared to ~200 nanoseconds to step an already-compiled statement.

Each `SqliteConnSlot` owns a per-connection **64-slot LRU cache** indexed by `(sql_hash, sql_bytes)`:
1. On `db_prepare`, KBoot hashes the SQL slice and scans the 64 cached entries under the slot's per-connection mutex.
2. **Cache hit** (`kboot_orm::db_cache_hits` increments): calls `sqlite3_reset(stmt)` + `sqlite3_clear_bindings(stmt)`, updates the LRU timestamp, and returns the live `sqlite3_stmt*` with **zero heap allocation and zero SQL re-parsing** (`4.08M qps` on indexed point lookups).
3. **Cache miss** (`kboot_orm::db_cache_misses` increments): calls `sqlite3_prepare_v2`. If all 64 slots are occupied, it calls `sqlite3_finalize` on the least-recently-used idle statement and overwrites that slot, bounding prepared-statement memory strictly per connection.
4. On `db_close`, all 64 cached statements are finalized before `sqlite3_close_v2` so SQLite never leaks or returns `SQLITE_BUSY`.

### 10.3 Nested Savepoints (`NestedTxSavepoint.tla`)

When an outer checkout transaction calls a reusable helper (such as applying a promotional coupon that might fail a constraint), rolling back the entire outer transaction is wrong. `kboot_orm::db_savepoint(db, name)` (`kboot_orm.k:1247`) tracks `tx_depth` on `SqliteConnSlot` and emits `SAVEPOINT <name>`, `RELEASE SAVEPOINT <name>`, or `ROLLBACK TO SAVEPOINT <name>; RELEASE SAVEPOINT <name>`. `NestedTxSavepoint.tla` verifies strict LIFO stack ordering (`StrictLifoNesting`) and confirms that rolling back an inner savepoint reverts only inner writes while leaving the outer transaction's uncommitted rows intact (`InnerRollbackPreservesOuter`).

### 10.4 SHA-256 Drift-Checked Migrations & Expand-Contract Upgrades

Two migration hazards routinely cause production outages:
1. **History Tampering (`MigrationLedger.tla`)**: Editing an already-applied migration file causes staging and production schemas to diverge silently. `kboot_orm::run_migration_checked` (`kboot_orm.k:1969-2045`) executes the DDL, records `(version, name, applied_at_ms)` in `_kboot_migrations`, and records `(version, checksum)` in `_kboot_migration_checksums` **in one atomic transaction**. On subsequent boots, if `migration_applied(db, version)` is true:
   - Missing checksum row when `checksum.len > 0` -> fails closed with `migration_checksum_missing`.
   - `recorded[..] != checksum` -> fails closed with `migration_checksum_drift` before opening the HTTP listener.
   - Multi-pod startup races are serialized by `using var mlock = kboot_orm::migration_lock_guard_acquire(db, holder_id, now_ms, ttl_ms)`.
2. **Rolling Deploy Schema Skew (`UpgradeRollback.tla`)**: Dropping or renaming a column while old pods still read it causes instant 500s. KBoot tracks schema transitions in `_kboot_schema_upgrades(app_name, active_version, target_version, min_reader_version, phase, epoch)`:
   - **Expand (`phase = 'expanding'`)**: Add new nullable columns/tables while keeping `min_reader_version = active_version` (both v1 and v2 pods compatible).
   - **Verify (`phase = 'verified'`)**: Backfill and verify data consistency.
   - **Contract (`kboot_orm::upgrade_contract`, `kboot_orm.k:5377`)**: Allowed **only** `WHERE phase = 'verified'`; atomically promotes `active_version = target_version, min_reader_version = target_version, phase = 'idle', epoch = epoch + 1`.
   - **Safe Rollback (`kboot_orm::upgrade_rollback_safe`, `kboot_orm.k:5397`)**: Allowed from `'expanding'` or `'verified'`; resets `target_version = active_version, min_reader_version = active_version, phase = 'rolled_back'`.
   - Every pod checks `kboot_orm::upgrade_check_reader_compat(db, app_name, my_version)` (`kboot_orm.k:5416`) at boot: `reader_version >= min_reader_version && reader_version <= target_version`.

---

## Chapter 11 · Pure-K PostgreSQL v3 Wire Driver, TLS 1.3 & Multi-Tenant RLS

### 11.1 Wire-Level Anatomy: Zero `libpq`, Fail-Closed TLS 1.3 & SCRAM-SHA-256

`kboot-orm` implements the PostgreSQL v3.0 wire protocol directly over K's non-blocking async sockets—eliminating `libpq` shared-library dependencies and blocking C socket reads that would stall `task_scope()` workers.

```
Client (Pure-K async fn)                         PostgreSQL 16 Backend
  │                                                        │
  ├── [00 00 00 08][04 D2 16 2F]  SSLRequest (8 bytes) ───►│  (1234.5679 protocol code)
  │◄─ 'S' (0x53) TLS accepted / 'N' (0x4E) refused ────────┤  If 'N' & PG_SSL_REQUIRE -> close()!
  │                                                        │
  │═══════════ Pure-K RFC 8446 TLS 1.3 Handshake ══════════│  Verified by PgTlsHandshake.tla
  │                                                        │
  ├── StartupMessage (len, 0x00030000, user, database) ───►│  NEVER sent cleartext on PG_SSL_REQUIRE
  │◄─ AuthenticationSASL ("SCRAM-SHA-256\0\0") ────────────┤
  ├── SASLInitialResponse ('p', client-first-bare) ───────►│
  │◄─ AuthenticationSASLContinue (r=nonce, s=salt, i=iter) ┤
  ├── SASLResponse ('p', client-proof via PBKDF2-SHA256) ─►│
  │◄─ AuthenticationSASLFinal (v=ServerSignature) ─────────┤  Verified via `checkfree fn ct_eq`!
  │◄─ ReadyForQuery ('Z', len=5, 'I' idle) ────────────────┤
```

`kboot_orm::pg_connect_tls_async` (`kboot_orm.k:6773`) exposes three explicit TLS modes: `PG_SSL_DISABLE` (`0`), `PG_SSL_PREFER` (`1`), and `PG_SSL_REQUIRE` (`2`). Under `PG_SSL_REQUIRE`, `PgTlsHandshake.tla` proves `NoCleartextOnRequire`: if the server replies `'N'` (active MITM downgrade) or certificate/TLS 1.3 handshake verification fails, the socket closes immediately before a single byte of `StartupMessage` or SCRAM credentials enters the wire.

### 11.2 Pipelined Extended Query Frame Anatomy (`pg_exec_params_async`)

Passing SQL with interpolated values risks injection; sending `Parse`, `Bind`, `Describe`, `Execute`, and `Sync` sequentially wastes 5 network round trips. `kboot_orm::pg_build_extended_packed` (`kboot_orm.k:6965-7013`) packs all five PostgreSQL v3 messages into one contiguous buffer flushed in **1 RTT**:

```
Packed wire buffer emitted by pg_build_extended_packed(sql, packed_params, wire):
┌──────────────────────────────────────────────────────────────────────────────┐
│ 'P' | be32(len) | 0x00 (unnamed stmt) | sql_utf8 | 0x00 | be16(0 param OIDs) │ Parse
├──────────────────────────────────────────────────────────────────────────────┤
│ 'B' | be32(len) | 0x00 (portal) | 0x00 (stmt) | be16(0) | be16(nparams)      │ Bind
│     | [be32(len_1) | bytes_1] ... [be32(len_n) | bytes_n] | be16(0)          │
├──────────────────────────────────────────────────────────────────────────────┤
│ 'D' | be32(6)   | 'P' (portal) | 0x00                                        │ Describe
├──────────────────────────────────────────────────────────────────────────────┤
│ 'E' | be32(9)   | 0x00 (portal) | be32(0 = unlimited rows)                   │ Execute
├──────────────────────────────────────────────────────────────────────────────┤
│ 'S' | be32(4)                                                                │ Sync
└──────────────────────────────────────────────────────────────────────────────┘
```

Safety checks enforced before writing a single byte:
- Rejects embedded NUL bytes in SQL (`if pg_has_nul(sql) { return false; }`).
- Pre-validates every `[be32(plen) | bytes]` entry inside `packed_params` (`plen >= 0 && pos + plen <= packed_params.len`) and enforces the PostgreSQL wire `i16` parameter limit (`nparams <= 32767`).
- `kboot_orm::pg_exec_params_async` (`kboot_orm.k:7015`) enforces a **16 MiB (`16,777,216` B)** response buffer ceiling during incremental `net::read_async` scanning (`pg_check_ready_inc`), preventing runaway `SELECT *` queries from exhausting RSS.

```k
var params: u8[>..] = [];
kboot_orm::pg_params_push(params, order_id[..]);
kboot_orm::pg_params_push(params, "paid");

var rows_json: u8[>..] = [];
let nrows = await kboot_orm::pg_exec_params_async(
    conn,
    "UPDATE orders SET status = $2 WHERE id = $1 RETURNING id, status",
    params[..],
    rows_json
);
```

### 11.3 Generation-Fenced `PgAsyncPool` & Cancel-Safe `PgAsyncTxGuard`

Async connection pooling introduces two severe corruption bugs if implemented naively:

1. **Stale Lease Double-Release (`PgAsyncPool.tla`)**: Task A times out and drops its lease; Task B checks out the same physical slot; Task A's late cleanup attempts to release the slot—freeing Task B's live connection to Task C. `kboot_orm::PgAsyncPool` (`kboot_orm.k:6402`, 1,088-byte slab with 32 slots × 4 words `[state, sock, lease_gen, reserved]`) increments `lease_gen` on every `pg_async_pool_acquire`. `pg_async_lease_release` verifies `lease.slot_gen == slot.lease_gen` under the pool lock and ignores mismatched releases (`NoDoubleReturn`, `NoCrossLeaseCorrupt`).
2. **Dirty Cancelled Transactions (`PgAsyncTxGuard.tla`)**: Look at the exact implementation of `kboot_orm::PgAsyncTxGuard` (`kboot_orm.k:7059-7142`):

```k
struct PgAsyncTxGuard {
    sock: i64 = -1,
    active: bool = false,
    committed: bool = false,
    rolled_back: bool = false,
    dirty_socket: bool = false,
    timeout_ms: i32 = 5000,
}

// Synchronous RAII unwind invoked on early return OR mid-`await` task cancellation:
fn dispose(tx: PgAsyncTxGuard&) {
    if tx.active && !tx.committed && !tx.rolled_back && tx.sock > 0 {
        tx.active = false;
        tx.rolled_back = true;
        var out: u8[>..] = [];
        if pg_exec_simple(tx.sock, "ROLLBACK", out) < 0 {
            tx.dirty_socket = true;       // Peer hung or socket broken -> poison flag!
        }
    }
}

fn pg_async_lease_apply_tx(lease: PgAsyncLease&, tx: const PgAsyncTxGuard&) {
    if tx.dirty_socket || tx.active {
        lease.broken = true;              // Tells PgAsyncPool to close & evict socket!
    }
}
```

Trace all four exit paths:
- **Commit succeeds** (`pg_async_tx_commit`): `active = false, committed = true, dirty_socket = false` -> socket returns cleanly to idle pool.
- **Commit fails** (e.g. deferred constraint violation): `pg_async_tx_commit` immediately issues `await pg_exec_simple_async(conn, "ROLLBACK", ...)`; if that rollback fails, `dirty_socket = true`.
- **Early return or cancel unwind** (`dispose(tx)`): attempts synchronous `pg_exec_simple(tx.sock, "ROLLBACK", out)`. If PostgreSQL acknowledges `ROLLBACK`, the socket stays clean; if the socket timed out, reset, or failed, `tx.dirty_socket` becomes `true`.
- **Pool return**: Calling `kboot_orm::pg_async_lease_apply_tx(lease, tx)` propagates `dirty_socket || active` into `lease.broken = true`, causing `pg_async_lease_release` to close and evict the socket rather than returning an in-transaction connection to the next caller (`CleanConnectionOnRelease`, `EvictOnDirtyRollback`).

### 11.4 Multi-Tenant `FORCE ROW LEVEL SECURITY` (`TenantPoolIsolation.tla`)

Application-layer `WHERE org_id = $1` filters fail the moment one developer forgets the predicate on a single report endpoint. KBoot enforces tenant isolation inside PostgreSQL itself:
1. `kboot_orm::db_pool_bind_tenant(conn, scope)` (`kboot_orm.k:4576`) validates `ProjectScope` and executes:
   ```sql
   SELECT set_config('app.org_id', ?, true),
          set_config('app.project_id', ?, true),
          set_config('app.actor_id', ?, true)
   ```
   The third argument (`true`) binds the GUC strictly to the current transaction.
2. Tables enable `ALTER TABLE orders ENABLE ROW LEVEL SECURITY; ALTER TABLE orders FORCE ROW LEVEL SECURITY;` with policies checking `org_id = current_setting('app.org_id', true)`.
3. Before returning a pooled connection to idle, `kboot_orm::db_pool_reset_session(conn, full_discard)` (`kboot_orm.k:4603`) rolls back any uncommitted transaction and executes either `DISCARD ALL;` or `SELECT set_config('app.org_id', '', false), ...`. If reset returns `false`, `db_pool_release` closes and evicts the connection unconditionally (`TenantPoolIsolation.tla`: `NoCrossTenantLeak`).

---

## Chapter 12 · Distributed Locks, Quota Reservations & Layered L1+L2 Cache

### 12.1 Lease-Fenced `DistributedLock` (`DistributedLock.tla`)

A naive lock storing only `(name, expires_at)` breaks under OS scheduling pauses: Process A's lock expires at `t = 30s`, Process B acquires the lock at `t = 31s`, and Process A resumes at `t = 32s` and executes `DELETE FROM locks WHERE name = 'billing_sweep'`—deleting Process B's live lock.

`kboot_orm::lock_acquire` (`kboot_orm.k:4261`) and RAII `kboot_orm::lock_acquire_guard` (`kboot_orm.k:4330`) store `(name, owner_token, lease_epoch, expires_at_ms)`:
- Acquiring an expired lock atomically increments `lease_epoch = lease_epoch + 1` and replaces `owner_token`.
- `kboot_orm::lock_release` executes `DELETE FROM _kboot_locks WHERE name = ? AND owner_token = ? AND lease_epoch = ?`—Process A's stale `(owner_token, lease_epoch)` matches 0 rows and cannot touch Process B's lock (`MutualExclusion`, `NoStaleOwnerRelease`).
- Callers can pass `lock.lease_epoch` to downstream storage engines as a monotonic fencing token.

### 12.2 Two-Phase `QuotaReservation` (`QuotaReservation.tla`)

Deduction-after-completion fails for concurrent AI token or GPU billing: if a tenant has 10,000 tokens remaining and 10 parallel requests each read `used = 0` before calling an LLM, all 10 proceed and overspend the quota by 10x.

KBoot implements atomic **Reserve -> Settle / Release** (`kboot_orm.k:5670-5850`):

```
Invariant: used_units + SUM(active reserved_units) <= limit_units

1. quota_reserve(db, acct, res_id, est=2000, ttl_ms, now_ms)
   └─ Checks `used + reserved + est <= limit`; inserts idempotent row keyed by `res_id`.
2. Work executes (e.g. LLM call consumes actual=1350 tokens).
3a. Success -> quota_settle(db, res_id, actual=1350, now_ms)
   └─ Atomically: `used += 1350`, `reserved -= 2000`, status = 'settled' (refunds 650 headroom).
3b. Failure / Cancel -> quota_release(db, res_id, now_ms)
   └─ Atomically: `reserved -= 2000`, status = 'released' (full 2000 refunded).
```

`QuotaReservation.tla` proves `BudgetNeverExceeded` and `ReservationConservation` even when settlement retries or reservation leases expire concurrently.

### 12.3 Epoch-Fenced L1+L2 `LayeredCache` (`LayeredCacheInvalidation.tla`)

An in-process L1 cache eliminates Redis network round trips on hot permission/config reads, but creates a window where revoked credentials remain cached in L1 until TTL expiry.

`kboot_realtime::LayeredCache` (`packages/kboot-realtime/kboot_realtime.k:1308-1419`) pairs a zero-heap 64-slot L1 array with Redis RESP2 L2:

```k
struct L1CacheEntry {
    key: u8[..127] = "",
    val: u8[..511] = "",
    epoch: i64 = 0,
    expires_at_ms: i64 = 0,
    occupied: bool = false,
}

struct LayeredCache {
    entries: L1CacheEntry[64] = [L1CacheEntry { .. }; 64],
    cache_epoch: i64 = 1,
    l1_hits: i64 = 0,
    l2_hits: i64 = 0,
    misses: i64 = 0,
    invalidations: i64 = 0,
}
```

- **Read path (`kboot_realtime::layered_cache_get`)**: Computes `idx = (hash(key) & 63) as i64`. Hits L1 **only** when `occupied && key == target && entry.epoch == cache.cache_epoch && entry.expires_at_ms > now_ms`. Otherwise evicts the stale slot, queries L2 Redis (`GET key`), and backfills L1 stamped with the current `cache.cache_epoch`.
- **Single-key invalidation (`kboot_realtime::layered_cache_invalidate`)**: Evicts the L1 slot, sends `DEL key` to L2 Redis, and optionally publishes `key` on a Redis Pub/Sub invalidation channel for sibling pods.
- **O(1) Global Flush (`kboot_realtime::layered_cache_bump_epoch`)**: Increments `cache.cache_epoch += 1` in a single integer operation—instantly invalidating all 64 L1 entries on emergency events (such as tenant suspension or policy revocation) without scanning slots (`NoStaleReadAfterInvalidate`, `NoRevokedEntryServedFromL1`).

### 12.4 Part III Anti-Patterns & Diagnostic Checklist

| Anti-Pattern | Failure Mode | KBoot Remedy |
| :--- | :--- | :--- |
| Running SQL queries inside `kboot_routes::*` | Breaks 4-layer DDD isolation (`kboot audit` fails CI) | Dispatch typed commands/queries via `kboot_ddd::dispatch_command` / `dispatch_query` |
| Calling `aggregate_mark_persisted(meta)` before `tx_guard_commit` | Rolled-back tx leaves stale `loaded_version` in memory | Let `db_cas_version` handle autocommit, or call `aggregate_mark_persisted` strictly after `tx_guard_commit` succeeds |
| Using `PG_SSL_PREFER` in production networks | Active MITM can reply `'N'` to `SSLRequest` and force cleartext SCRAM | Always configure `kboot_orm::PG_SSL_REQUIRE` in production |
| Releasing a `PgAsyncLease` without `pg_async_lease_apply_tx` | Socket with failed `ROLLBACK` returns to idle pool and poisons next request | Always invoke `kboot_orm::pg_async_lease_apply_tx(lease, tx)` before `pg_async_lease_release` |
| Interpolating SQL strings instead of `pg_params_push` | SQL injection + defeats PostgreSQL statement plan reuse | Pack all user values with `kboot_orm::pg_params_push` + `pg_exec_params_async` |

---

Next: **[Part IV · Durable Queues, Saga Workflows & Resilient Mesh →](part4-queues-workflows-mesh.md)**
