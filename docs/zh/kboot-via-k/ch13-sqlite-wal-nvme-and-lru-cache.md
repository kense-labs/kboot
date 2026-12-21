# 第 13 章 · NVMe WAL 物理、MSB 指针标记、64 槽 LRU 与防漂移迁移

从 DRAM 内存（~80 ns）跨越到 NVMe 闪存硬件落盘屏障（`fsync` / macOS `F_FULLFSYNC`：~100 µs – 2 ms），延迟暴涨了**四个数量级**。本章剖析 `kboot-orm` 如何结合 NVMe 顺序追加物理（WAL）、x86-64/ARM64 48 位规范虚拟地址 MSB 指针标记与 64 槽 LRU 预编译缓存，在 SQLite JSON 点查上跑出 **`5.05M qps`**（快于 Rust `rusqlite + serde_json` 1.46 倍），在 100 行 JSON 流上跑出 **`161.9K qps`**（快于 Rust 1.83 倍）。

---

## 13.1 NVMe 闪存物理：`F_FULLFSYNC` 屏障 vs WAL 顺序追加

NVMe SSD 内部按 4 KiB–16 KiB 闪存页与数 MB 擦除块组织，前端配有易失性控制器 DRAM 写缓存：

| SQLite 日志模式 | 单次提交磁盘 I/O 模式 | 硬件落盘屏障 | 读并发能力 | 典型写吞吐 |
| :--- | :--- | :--- | :--- | :---: |
| **`DELETE` + `synchronous = FULL`** | 随机覆写主 `.db` 4 KiB B-Tree 页 + 建删回滚日志 | 2–3 次 `fsync`/`F_FULLFSYNC`（~1–5 ms 停顿） | 写期间阻塞所有读者 | ~200 – 1,500 tx/s |
| **`WAL` + `synchronous = FULL`** | 顺序追加至 `-wal` | 每提交 1 次 `F_FULLFSYNC` | 零阻塞（`-shm` `mmap`） | ~800 – 4,000 tx/s |
| **`WAL` + `synchronous = NORMAL`** *(KBoot 默认)* | 顺序追加至 OS 页缓存（`-wal`）；约每 1,000 页 Checkpoint 才 `fsync` | **提交路径 0 屏障**（抗 `SIGKILL` 崩溃） | 零阻塞（`-shm` `mmap`） | **50,000 – 150,000+ tx/s** |

`sqlite_open_raw` 自动启用 `WAL`、`synchronous = NORMAL`、`busy_timeout = 5000` 与 `foreign_keys = ON`；因为 `-shm` 索引文件直接 `mmap` 进进程地址空间，读者可在内存中直接定位最新提交帧，无需对 WAL 头发起 `read()` 系统调用。

---

## 13.2 48 位规范虚拟地址硬件技巧：`PG_STMT_TAG` MSB 指针标记

查看 `packages/kboot-orm/kboot_orm.k:107`：`let PG_STMT_TAG: u64 = 0x8000000000000000;`。

```
64 位规范虚拟地址位图（x86-64 四级页表 & ARM64 48 位 TTBR0 用户态地址）：
  Bit 63       Bits 62..48（符号扩展）              Bits 47..0（用户态虚拟偏移）
  ┌─────┬──────────────────────────────────────┬──────────────────────────────────────────────────┐
  │  0  │ 000000000000000（用户态恒为 0！）       │ 原生 malloc() sqlite3_stmt* 指针                 │
  ├─────┼──────────────────────────────────────┼──────────────────────────────────────────────────┤
  │  1  │ 000000000000000（PG_STMT_TAG 置位！）   │ 纯 K g_pg_slots[0..127] 语句槽索引               │
  └─────┴──────────────────────────────────────┴──────────────────────────────────────────────────┘
```

因为用户态堆指针的 Bit 63 在硬件上恒为 `0`，检测 `(stmt & PG_STMT_TAG) != 0` 只需**1 条符号位测试指令（1 个时钟周期）**即可区分 SQLite 与 PostgreSQL 句柄，零 Tagged Union 结构体填充开销。

---

## 13.3 64 槽 LRU 预编译语句缓存剖析（`5.05M qps`）

`SqliteConnSlot`（`kboot_orm.k:78-105`）内置 64 个栈内联 `StmtCacheSlot { hash, stmt, lru, in_use, sql: u8[..511] }`：
- 命中时（`kboot_orm::db_cache_hits`）先比 8 字节 `hash` 再比 `sql[..]`，仅调 `sqlite3_reset` + `sqlite3_clear_bindings` 直接复用 VDBE 字节码；配合 `sqlite_rows_json` 将 `sqlite3_column_text` 直接流式写入 `u8[>..]`（零中间行对象），跑出 **`5.05M qps`** 与 100 行流 **`161.9K qps`**；
- 未命中时（`kboot_orm::db_cache_misses`）满槽即淘汰 `lru` 最小的空闲槽并立刻 `sqlite3_finalize`，严格封顶内存。

---

## 13.4 嵌套保存点、SHA-256 防漂移迁移与三阶段在线升级

- **嵌套保存点（`NestedTxSavepoint.tla`）**：`kboot_orm::db_savepoint`（`kboot_orm.k:1247`）按 `tx_depth` 严格 LIFO 嵌套，内层回滚不破坏外层未提交写入；
- **SHA-256 防漂移迁移（`MigrationLedger.tla`）**：`kboot_orm::run_migration_checked`（`kboot_orm.k:1969-2045`）同事务落盘 DDL 与 `_kboot_migration_checksums`，重启检测到校验和缺失或漂移在开端口前即 Fail-Closed 拒启；多实例启动经 `using var mlock = kboot_orm::migration_lock_guard_acquire(...)` 串行化；
- **零停机扩缩升级（`UpgradeRollback.tla`）**：按 `expanding -> verified -> idle`（`upgrade_contract`）或无损回滚（`upgrade_rollback_safe`）演进，各节点启动校验 `upgrade_check_reader_compat`。

---

下一章：**[第 14 章 · 纯 K PostgreSQL v3 线协议、单 RTT 扩展查询与多租户 RLS →](ch14-postgres-v3-wire-tls-and-rls.md)**
