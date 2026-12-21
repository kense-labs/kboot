# Chapter 13 · NVMe WAL Physics, Pointer Tagging, 64-Slot LRU & Drift-Checked Migrations

Moving from RAM (~80 ns) to NVMe flash storage (~100 µs – 2 ms for a write-barrier `fsync`) crosses a **four-order-of-magnitude hardware cliff**. This chapter explains how `kboot-orm` exploits NVMe sequential append physics (WAL), x86-64/ARM64 48-bit virtual address MSB pointer tagging, and a 64-slot LRU prepared-statement cache to reach **`5.05M qps`** on SQLite JSON queries (`1.46x` faster than Rust `rusqlite + serde_json`) and **`161.9K qps`** on 100-row JSON streams (`1.83x` faster than Rust).

---

## 13.1 NVMe Flash Physics: Why WAL + `synchronous = NORMAL` Changes Everything

An NVMe SSD writes internally in 4 KiB–16 KiB flash pages inside multi-megabyte erase blocks, fronted by a volatile DRAM write cache inside the SSD controller:
- **Rollback Journal + `synchronous = FULL`**: Every commit writes dirty 4 KiB B-tree pages to random offsets in the main `.db` file AND issues two hardware `fsync` / macOS `F_FULLFSYNC` controller flush barriers—stalling the writer thread for **0.5–5 ms per commit** (capping throughput at ~200–1,500 commits/sec) while blocking concurrent readers.
- **SQLite WAL + `PRAGMA synchronous = NORMAL`** (KBoot's automatic default in `sqlite_open_raw`):
  1. Writers append 4 KiB frames **sequentially** to the `-wal` file in the OS page cache—turning random disk I/O into sequential append and eliminating per-commit `F_FULLFSYNC` stalls!
  2. Readers read immutable page snapshots concurrently with zero writer blocking via the shared-memory `-shm` WAL-index (`mmap`ed directly into process virtual address space).
  3. Crash durability is preserved against process crashes (`SIGKILL`); `fsync` occurs only during periodic WAL checkpoints (every ~1,000 pages).

---

## 13.2 48-Bit Virtual Address Hardware Trick: `PG_STMT_TAG` MSB Pointer Tagging

Look at line `107` of `packages/kboot-orm/kboot_orm.k`:

```k
let PG_STMT_TAG: u64 = 0x8000000000000000;
```

Why does KBoot represent *both* a native C `sqlite3_stmt*` pointer AND a Pure-K PostgreSQL statement handle inside a single 8-byte `u64` with zero tagged-union struct overhead?
- On both **x86-64 (4-level/5-level paging)** and **ARM64 (48-bit TTBR0 user VA)**, canonical user-space virtual addresses always sit in the lower half of the 64-bit address space (`0x0000_0000_0000_0000` .. `0x0000_7FFF_FFFF_FFFF`). **Bit 63 (`0x8000_0000_0000_0000`) is ALWAYS `0` for every valid `sqlite3_stmt*` pointer** returned by `malloc`!
- Setting bit 63 (`PG_STMT_TAG | slot_idx`) lets every `sqlite_bind_*` / `sqlite_step` / `sqlite_finalize` dispatch between SQLite and PostgreSQL via **one single sign-bit check (`TST x0, #0x8000000000000000` / `JS` — 1 cycle)** with 0 extra bytes of handle padding.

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
    active: bool = false,
    is_pg: bool = false,
    raw_db: u64 = 0,
    mu: u64 = 0,
    tx_depth: i32 = 0,
    clock: u64 = 0,
    hits: i64 = 0,
    misses: i64 = 0,
    cache: StmtCacheSlot[64] = [StmtCacheSlot { .. }; 64],
}
```

Compiling SQL text via `sqlite3_prepare_v2` costs ~2–6 µs (10–30x slower than stepping compiled VDBE bytecode). On every `db_prepare`:
1. KBoot hashes the SQL slice (`u64`) and checks the 64 inline `StmtCacheSlot` entries—comparing the 8-byte `hash` integer first before touching `sql[..]` bytes.
2. **Hit** (`kboot_orm::db_cache_hits`): calls `sqlite3_reset` + `sqlite3_clear_bindings` and returns the live `sqlite3_stmt*` with **0 mallocs**—reaching **`5.05M qps`** on `sqlite_select_json` (direct `sqlite_rows_json` streaming into `u8[>..]` without intermediate row structs!) and **`161.9K qps`** on 100-row JSON queries (`1.83x` faster than Rust `rusqlite + serde_json`).
3. **Miss** (`kboot_orm::db_cache_misses`): compiles via `sqlite3_prepare_v2`, evicts and calls `sqlite3_finalize` on the lowest-`lru` idle slot if full, bounding statement memory strictly per connection.

---

## 13.4 Nested Savepoints, SHA-256 Drift-Checked Migrations & Expand-Contract Upgrades

- **Nested Savepoints (`NestedTxSavepoint.tla`)**: `kboot_orm::db_savepoint(db, name)` (`kboot_orm.k:1247`) tracks `tx_depth` and emits `SAVEPOINT` / `RELEASE` / `ROLLBACK TO`, preserving outer uncommitted rows when inner optional helpers roll back (`StrictLifoNesting`, `InnerRollbackPreservesOuter`).
- **SHA-256 Drift-Checked Migrations (`MigrationLedger.tla`)**: `kboot_orm::run_migration_checked` (`kboot_orm.k:1969-2045`) runs DDL and writes both `_kboot_migrations` and `_kboot_migration_checksums` atomically in one transaction. On reboot, missing or drifted checksums fail closed (`migration_checksum_missing` / `migration_checksum_drift`) before opening the TCP listener. Concurrent pod boots are serialized by `using var mlock = kboot_orm::migration_lock_guard_acquire(...)`.
- **Zero-Downtime Rolling Upgrades (`UpgradeRollback.tla`)**: Online schema evolution follows `expanding -> verified -> idle` (`kboot_orm::upgrade_contract`, `kboot_orm.k:5377`) or safe revert (`kboot_orm::upgrade_rollback_safe`, `kboot_orm.k:5397`), while every booting pod enforces `kboot_orm::upgrade_check_reader_compat` (`reader_version >= min_reader_version && reader_version <= target_version`).

---

Next: **[Chapter 14 · Pure-K PostgreSQL v3 Wire Protocol, Single-RTT Extended Query & RLS →](ch14-postgres-v3-wire-tls-and-rls.md)**
