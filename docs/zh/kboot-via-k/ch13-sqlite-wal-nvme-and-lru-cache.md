# 第 13 章 · NVMe WAL 物理、MSB 指针标记、64 槽 LRU 与防漂移迁移

从 DRAM 内存（~80 ns）跨越到 NVMe 闪存落盘屏障（`fsync` ~100 µs – 2 ms），延迟暴涨了**四个数量级**。本章剖析 `kboot-orm` 如何结合 NVMe 顺序写物理（WAL）、x86-64/ARM64 48 位虚拟地址高位指针标记（Pointer Tagging）与 64 槽 LRU 预编译语句缓存，在 SQLite JSON 点查上跑出 **`5.05M qps`**（快于 Rust `rusqlite + serde_json` 1.46 倍），在 100 行 JSON 流式查询上跑出 **`161.9K qps`**（快于 Rust 1.83 倍）。

---

## 13.1 NVMe 闪存物理：为何 WAL + `synchronous = NORMAL` 改变吞吐量级

NVMe SSD 内部以 4 KiB–16 KiB 闪存页和数 MB 擦除块为单位落盘，前端带有易失性控制器写缓存：
- **Rollback Journal + `synchronous = FULL`**：每次提交都要随机覆写主 `.db` 文件中的 4 KiB B-tree 页，并下发两次硬件 `fsync` / macOS `F_FULLFSYNC` 写屏障——每笔提交停顿 **0.5–5 ms**，且阻塞所有并发读；
- **SQLite WAL + `PRAGMA synchronous = NORMAL`**（KBoot `sqlite_open_raw` 自动启用）：
  1. 写入转化为对 `-wal` 文件的**纯顺序页缓存追加**，免除每提交一次硬件 `F_FULLFSYNC` 停顿；
  2. 读者借助 `mmap` 映射进虚拟地址空间的 `-shm` WAL 索引并发读取不可变快照，读写彻底互不阻塞；
  3. 仍保证进程崩溃（`SIGKILL`）数据完整，仅在周期性 WAL Checkpoint（约每 1,000 页）触发 `fsync`。

---

## 13.2 48 位虚拟地址硬件技巧：`PG_STMT_TAG` MSB 指针标记

查看 `packages/kboot-orm/kboot_orm.k:107`：

```k
let PG_STMT_TAG: u64 = 0x8000000000000000;
```

为何 KBoot 能用**同一个 8 字节 `u64`** 零开销同时承载原生 C `sqlite3_stmt*` 指针与纯 K PostgreSQL 语句槽索引？
- 在 **x86-64** 与 **ARM64（48 位用户态 VA）** 上，所有合法用户态虚拟地址均落在下半空间（`0x0000_0000_0000_0000` .. `0x0000_7FFF_FFFF_FFFF`），**最高位 Bit 63（`0x8000_0000_0000_0000`）对任意 `malloc` 返回的 `sqlite3_stmt*` 永远为 `0`**；
- 对 PostgreSQL 语句句柄置位 Bit 63（`PG_STMT_TAG | slot_idx`）后，每次 `sqlite_bind_*` / `sqlite_step` / `sqlite_finalize` 只需**一条符号位测试指令（1 个周期）**即可分流，零 Tagged Union 结构体对齐填充开销。

---

## 13.3 64 槽 LRU 预编译语句缓存剖析（`5.05M qps`）

查看 `SqliteConnSlot`（`packages/kboot-orm/kboot_orm.k:78-105`）：

```k
struct StmtCacheSlot {
    hash: u64 = 0,
    stmt: u64 = 0,          // 已编译的 sqlite3_stmt* VDBE 字节码句柄
    lru: u64 = 0,           // 单调逻辑时钟戳
    in_use: bool = false,
    sql: u8[..511] = "",    // 栈内联 SQL 文本（零堆分配）
}

struct SqliteConnSlot {
    active: bool = false, is_pg: bool = false, raw_db: u64 = 0,
    mu: u64 = 0, tx_depth: i32 = 0, clock: u64 = 0,
    hits: i64 = 0, misses: i64 = 0,
    cache: StmtCacheSlot[64] = [StmtCacheSlot { .. }; 64],
}
```

每次 `db_prepare` 先比对 8 字节 `hash` 整数再比对 `sql[..]`：
- **命中**（`kboot_orm::db_cache_hits`）：仅调 `sqlite3_reset` + `sqlite3_clear_bindings` 直接复用 VDBE 字节码，零堆分配，配合 `sqlite_rows_json` 直接流式写 JSON（跳过中间行结构体）跑出 **`5.05M qps`** 与 100 行流 **`161.9K qps`**；
- **未命中**（`kboot_orm::db_cache_misses`）：调用 `sqlite3_prepare_v2`，满槽时立即对最久未用槽位执行 `sqlite3_finalize`，严格封顶单连接内存。

---

## 13.4 嵌套保存点、SHA-256 防漂移迁移与三阶段在线升级

- **嵌套保存点（`NestedTxSavepoint.tla`）**：`kboot_orm::db_savepoint(db, name)`（`kboot_orm.k:1247`）跟踪 `tx_depth`，内层回滚绝不破坏外层未提交写入；
- **SHA-256 防漂移迁移（`MigrationLedger.tla`）**：`kboot_orm::run_migration_checked`（`kboot_orm.k:1969-2045`）同事务落盘 DDL 与 `_kboot_migration_checksums`，重启发现校验和漂移或缺失直接 Fail-Closed 拒启；多实例启动由 `using var mlock = kboot_orm::migration_lock_guard_acquire(...)` 串行化；
- **滚动升级兼容（`UpgradeRollback.tla`）**：按 `expanding -> verified -> idle`（`upgrade_contract`）或安全回退（`upgrade_rollback_safe`）演进，各节点启动校验 `upgrade_check_reader_compat`。

---

下一章：**[第 14 章 · 纯 K PostgreSQL v3 线协议、单 RTT 扩展查询与多租户 RLS →](ch14-postgres-v3-wire-tls-and-rls.md)**
