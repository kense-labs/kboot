# `kboot-orm`：双引擎连接管理、64 槽 LRU 缓存与 `@Table` 模型建模

> **所属子包**：`packages/kboot-orm/kboot_orm.k`（4,330 行，100% Pure K）  
> **核心职责**：以统一 `Db` 句柄同时驱动原生 SQLite WAL（每连接 64 槽 LRU 预编译语句缓存）与纯 K 实现的 PostgreSQL Wire Protocol v3（支持 SCRAM-SHA-256 认证与自动 SQL 占位符改写）。

## 1. 双引擎架构与零外部 C 包装层

| 后端驱动 | 连接入口 | 核心工程特性 |
| :--- | :--- | :--- |
| **SQLite WAL** | `db_open_sqlite(path, readonly = false)` 或 `db_open_url("orders.db")` | 通过 K 原生 `extern` 直连系统 `libsqlite3`（0 胶水 C 文件）；自动开启 `WAL`、`foreign_keys=ON`、`busy_timeout=5000`；每连接内置 **64 槽 FNV-1a LRU 预编译语句缓存**（热点主键查询实测 **659k ops/s**） |
| **PostgreSQL v3** | `db_open_postgres(host, port, user, pass, db)` 或 `db_open_url("postgres://...")` | 100% 纯 K TCP 协议栈；内置纯 K SHA-256/HMAC/PBKDF2 实现 **SCRAM-SHA-256**（默认支持 `pg_connect_scram_only` 拒绝明文密码）；自动通过 `pg_translate_sql` 将 SQLite `?` 占位符与 `INSERT OR IGNORE` 改写为 PG `$1..$N` 与 `ON CONFLICT DO NOTHING` |

## 2. 编译期 ORM 模型装饰器

在 `kboot_models` 命名空间定义结构体并标注 4 个装饰器即可被 `kboot_orm::auto_migrate_models` 自动建表建索引：

| 装饰器 | 目标 | 签名 | 生成 DDL / 效果 |
| :--- | :--- | :--- | :--- |
| `@Table` | `struct` | `@Table("orders")` | 指定表名（经 `is_safe_sql_ident` 防注入校验） |
| `@PrimaryKey` | `field` | `@PrimaryKey` | 标注主键列，供 `find_by_id` / `update_model` / `delete_by_id` 定位 |
| `@Column` | `field` | `@Column("amount_cents", "INTEGER", false)` | 声明列名、SQL 类型与 `nullable` 标志（`false` -> `NOT NULL`） |
| `@Indexed` | `field` | `@Indexed` | 额外生成 `CREATE INDEX IF NOT EXISTS idx_<table>_<col>` |

```k
@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("customer_email", "TEXT", false)
    customer_email: u8[..127] = "",

    @Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,

    @Column("version", "INTEGER", false)
    version: i64 = 1,

    @Column("updated_at_ms", "INTEGER", false)
    updated_at_ms: i64 = 0,
}
```

## 3. 连接管理与预编译缓存观测 API

| 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `db_open_sqlite` | `db_open_sqlite(path, readonly = false) -> Db, DomainError` | 打开文件库或 `":memory:"`，自动应用 WAL 与外键 pragma |
| `db_open_postgres` | `db_open_postgres(host, port, user, pass, db) -> Db, DomainError` | 连接 PostgreSQL v3（支持自动重连） |
| `db_open_url` | `db_open_url(url) -> Db, DomainError` | 智能识别 `postgres://` / `postgresql://` 与本地 SQLite 路径 |
| `db_close` | `db_close(db)` | 关闭连接并安全释放所有 64 槽缓存的 `sqlite3_stmt` |
| `db_exec` / `db.exec` | `exec(db, sql) -> DomainError` | 执行 DDL 或无结果集 SQL（自动带 `SQLITE_BUSY` 重试） |
| `db_prepare` / `db_prepare_fast` | `db_prepare(db, sql) -> u64, DomainError` | `db_prepare` 返回独立句柄；`db_prepare_fast` 命中 64 槽 LRU 缓存 |
| `db_cache_hits` / `db_cache_misses` | `db_cache_hits(db) -> i64` | 观测预编译缓存命中率，用于性能调优 |
| `create_table_sql<T>` / `create_indexes_sql<T>` | `create_table_sql<T>(out)` | 编译期导出 `CREATE TABLE` / `CREATE INDEX` DDL |
| `auto_migrate_models` | `auto_migrate_models(db) -> i64, DomainError` | 自动建表并建索引所有 `kboot_models::*` 结构体 |
| `models_manifest_json` | `models_manifest_json(out)` | 导出全部已注册数据模型的 Schema 元数据 JSON |
| `query_as<T>` / `query_one_as<T>` / `insert_batch<T>` | 编译期强类型查询映射与原子批量写入 | 按列名自动映射任意 JOIN/聚合查询到强类型 DTO 结构体 + 单预编译语句原子批量插入 |
| `pg_async_pool_open` / `pg_async_pool_acquire` / `PgAsyncLease` | 取消安全异步 PostgreSQL 连接池（`using var`） | 有界容量、代际围栏、连接取消 `defer` 必回滚槽位（`PgAsyncPool.tla` 形式化证明） |
| `lock_acquire_guard` / `DistributedLockGuard` | `using var lk = lock_acquire_guard(...)` | 租约围栏分布式锁 `using` RAII 自动释放守卫 |

## 4. 常见陷阱与排障

- **优先使用 `using var db = kboot_orm::db_open_using(...)` 与 `using var tx = kboot_orm::tx_guard_begin(db)`**：无论正常返回、早退还是 `async` 任务取消，均自动关闭连接并回滚未提交事务，彻底消除句柄泄漏。
- **`db_stmt_using` vs `db_prepare_fast`**：一次性语句优先用 `using var st = kboot_orm::db_stmt_using(db, sql);` 自动释放；`db_prepare_fast` 命中的缓存语句只做 `sqlite_reset(stmt)`，切勿手动 finalize！

- **云端 PostgreSQL 16 加密直连（`PgTlsConn`）**：通过 `pg_connect_tls_async(..., kboot_orm::PG_SSL_REQUIRE, ca_der, ...)` 与 `pg_tls_exec_simple_async` 启用标准 `SSLRequest` + 纯 K RFC 8446 TLS 1.3 加密握手（`PG_SSL_REQUIRE` 下拒绝任何明文降级，经 `PgTlsHandshake.tla` 证明）。

- 下一篇：[kboot-orm · 编译期 CRUD、QueryBuilder、校验和迁移与热备](kboot-orm-crud.html)
- 教材配套：[第 4 章 · ORM 引擎、迁移校验、CAS 与事务外箱](../tutorial/ch04-orm-transactions.html)
