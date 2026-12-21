# Chapter 13 · NVMe WAL Physics, Pointer Tagging, 64-Slot LRU & Drift-Checked Migrations

Moving from RAM (~80 ns) to an NVMe SSD hardware write barrier (`fsync` / macOS `F_FULLFSYNC`: ~100 µs – 2 ms) crosses a **four-order-of-magnitude latency cliff**. This chapter explains how `kboot-orm` exploits NVMe sequential-append WAL physics, x86-64/ARM64 48-bit canonical virtual-address MSB pointer tagging, and a 64-slot LRU prepared-statement cache to reach **`5.05M qps`** on SQLite JSON lookups (`1.46x` faster than Rust `rusqlite + serde_json`) and **`161.9K qps`** on 100-row JSON streams (`1.83x` faster than Rust).

---

## 13.1 NVMe Flash Physics: `F_FULLFSYNC` Barriers vs WAL Sequential Append

An NVMe SSD stores data in 4 KiB–16 KiB NAND flash pages grouped into multi-megabyte erase blocks, buffered behind a volatile controller DRAM cache:

| SQLite Journal Mode | Disk I/O Pattern per Commit | Hardware Flush Barriers | Reader Concurrency | Typical Write Throughput |
| :--- | :--- | :--- | :--- | :---: |
| **`DELETE` + `synchronous = FULL`** | Random 4 KiB B-tree page overwrites + rollback journal create/unlink | 2–3 `fsync`/`F_FULLFSYNC` (~1–5 ms stall) | Readers blocked during write | ~200 – 1,500 tx/s |
| **`WAL` + `synchronous = FULL`** | Sequential append to `-wal` | 1 `F_FULLFSYNC` per commit | Zero reader blocking (`-shm` `mmap`) | ~800 – 4,000 tx/s |
| **`WAL` + `synchronous = NORMAL`** *(KBoot default)* | Sequential append to OS page cache (`-wal`); `fsync` only on ~1,000-page checkpoint | **0 barriers on commit** (crash-safe vs `SIGKILL`) | Zero reader blocking (`-shm` `mmap`) | **50,000 – 150,000+ tx/s** |

Every file-backed SQLite connection opened by `sqlite_open_raw` configures `PRAGMA journal_mode = WAL`, `PRAGMA synchronous = NORMAL`, `PRAGMA busy_timeout = 5000`, and `PRAGMA foreign_keys = ON`. Because the `-shm` WAL-index file is `mmap`ed directly into process virtual memory, readers resolve the latest committed frame offset in RAM without issuing a `read()` syscall on the WAL header.

---

## 13.2 48-Bit Canonical Virtual Address Trick: `PG_STMT_TAG` MSB Pointer Tagging

Look at `packages/kboot-orm/kboot_orm.k:107`:

```k
let PG_STMT_TAG: u64 = 0x8000000000000000;
```

How does KBoot store *either* a native C `sqlite3_stmt*` heap pointer *or* a Pure-K PostgreSQL statement slot index inside a single 8-byte `u64` with zero tagged-union struct padding?

```
64-Bit Canonical Virtual Address Layout (x86-64 4-Level Paging & ARM64 48-Bit TTBR0):
  Bit 63       Bits 62..48 (Sign Extension)       Bits 47..0 (User-Space Physical/Virtual Offset)
  ┌─────┬──────────────────────────────────────┬──────────────────────────────────────────────────┐
  │  0  │ 000000000000000 (ALWAYS 0 in user!)  │ Native malloc() sqlite3_stmt* pointer            │
  ├─────┼──────────────────────────────────────┼──────────────────────────────────────────────────┤
  │  1  │ 000000000000000 (PG_STMT_TAG set!)   │ Pure-K g_pg_slots[0..127] index                  │
  └─────┴──────────────────────────────────────┴──────────────────────────────────────────────────┘
```

Because user-space `malloc` pointers on x86-64 and ARM64 always sit in the lower canonical half (`0x0000_0000_0000_0000 .. 0x0000_7FFF_FFFF_FFFF`), bit 63 is **mathematically guaranteed to be `0`** for every `sqlite3_stmt*`. Testing `(stmt & PG_STMT_TAG) != 0` compiles to a single **1-cycle sign-bit test (`TBZ`/`JS`)** with zero struct tag overhead across every `sqlite_bind_*`, `sqlite_step`, and `sqlite_finalize` call.

---

## 13.3 Inside the 64-Slot LRU Prepared-Statement Cache (`5.05M qps`)

Inspect `SqliteConnSlot` (`packages/kboot-orm/kboot_orm.k:78-105`):

```k
struct StmtCacheSlot {
    hash: u64 = 0,
    stmt: u64 = 0,          // Compiled sqlite3_stmt* VDBE bytecode handle
    lru: u64 = 0,           // Monotonic logical clock tick
    in_use: bool = false,
    sql: u8[..511] = "",    // Inline SQL text (0 heap allocation)
}

struct SqliteConnSlot {
    active: bool = false, is_pg: bool = false, raw_db: u64 = 0,
    mu: u64 = 0, tx_depth: i32 = 0, clock: u64 = 0,
    hits: i64 = 0, misses: i64 = 0,
    cache: StmtCacheSlot[64] = [StmtCacheSlot { .. }; 64],
}
```

Compiling SQL via `sqlite3_prepare_v2` costs ~2–6 µs (10–30x slower than stepping compiled VDBE bytecode):
- **Fast hash pre-filter**: Scans `cache[0..64]` comparing the 8-byte `hash` integer first before touching `sql[..]` bytes.
- **Cache Hit (`kboot_orm::db_cache_hits`)**: Calls `sqlite3_reset` + `sqlite3_clear_bindings` and returns the live `sqlite3_stmt*` with **0 heap allocations**. Combined with `sqlite_rows_json` streaming columns directly from `sqlite3_column_text` into `u8[>..]` (skipping intermediate Rust/Go row structs + `serde_json::Value`), KBoot hits **`5.05M qps`** on `sqlite_select_json` (`1.46x` Rust) and **`161.9K qps`** on 100-row JSON streams (`1.83x` Rust).
- **Cache Miss (`kboot_orm::db_cache_misses`)**: Compiles via `sqlite3_prepare_v2`; if all 64 slots are occupied, immediately calls `sqlite3_finalize` on the lowest-`lru` idle slot so prepared-statement memory stays strictly bounded.

---

## 13.4 Nested Savepoints, SHA-256 Drift-Checked Migrations & Expand-Contract Upgrades

- **Nested Savepoints (`NestedTxSavepoint.tla`)**: `kboot_orm::db_savepoint(db, name)` (`kboot_orm.k:1247`) tracks `tx_depth` on `SqliteConnSlot`, emitting `SAVEPOINT`/`RELEASE`/`ROLLBACK TO` so optional inner helpers roll back without aborting outer writes (`StrictLifoNesting`, `InnerRollbackPreservesOuter`).
- **SHA-256 Drift-Checked Migrations (`MigrationLedger.tla`)**: `kboot_orm::run_migration_checked` (`kboot_orm.k:1969-2045`) executes DDL and atomically records `(version, name, applied_at_ms)` in `_kboot_migrations` + `(version, checksum)` in `_kboot_migration_checksums` inside one transaction. Any future boot detecting a missing or mismatched checksum fails closed (`migration_checksum_missing` / `migration_checksum_drift`) before opening the HTTP port. Concurrent startup races across pods are serialized by `using var mlock = kboot_orm::migration_lock_guard_acquire(...)`.
- **Online Expand-Contract Upgrades (`UpgradeRollback.tla`)**: Schema migrations advance through `expanding -> verified -> idle` (`kboot_orm::upgrade_contract`, `kboot_orm.k:5377`) or safe revert (`kboot_orm::upgrade_rollback_safe`, `kboot_orm.k:5397`), while every pod validates `kboot_orm::upgrade_check_reader_compat(db, app_name, my_version)` at boot.

---

Next: **[Chapter 14 · Pure-K PostgreSQL v3 Wire Protocol, Single-RTT Extended Query & RLS →](ch14-postgres-v3-wire-tls-and-rls.md)**
