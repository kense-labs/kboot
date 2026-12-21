# 第三卷 · 战略 DDD、CQRS 总线与双引擎持久化

> **第一性原理**：控制器只负责把字节流翻译为类型化意图，绝不触碰 SQL；聚合根用纯值类型守护业务不变量；事务在同一原子写入中提交业务状态与外箱事件；连接池将任何未提交或被取消的会话视为已污染，未经彻底清洗绝不放回空闲队列。

---

## 第 9 章 · 四层 DDD、编译期 CQRS 与事务外箱

### 9.1 为什么控制器绝不能直接操作 SQL

把 `db.insert(...)` 塞进 `@Post` 处理器，会把 HTTP 协议解析、入参校验、业务不变量与事务边界绞成一团无法独立测试的泥球。KBoot 强制践行四层架构（并由 `kboot audit` 自动静态巡检）：

```
HTTP / WS / Cron / CLI
        │  bind_and_validate (自动返回 422 ProblemDetail)
        ▼
  传输层 (kboot_routes::*)                 ← 零 SQL、零业务规则
        │  await kboot_ddd::dispatch_command / dispatch_query
        ▼
  应用层 (kboot_commands::*, kboot_queries::*)
        │  开启 using TxGuard / PgAsyncTxGuard，通过仓储读写聚合
        ▼
  领域层 (kboot_models::*)                 ← 纯值结构：Money、AggregateMeta、不变量
        │
        ▼
  基础设施层 (kboot_orm::*)                ← SQLite3 WAL / PG16 v3 线协议、外箱、分布锁
```

### 9.2 零堆分配编译期 CQRS 总线

不同于传统反射中介者框架在启动期构建哈希表并把命令装箱到堆上，`kboot_ddd::dispatch_command`（`kboot_ddd.k:809`）与 `kboot_ddd::dispatch_query`（`kboot_ddd.k:814`）在**编译期**通过 `const for` 扫描 `kboot_commands::*` 与 `kboot_queries::*`，直接把 `@Command("orders.create")` 静态派发至 `@CommandHandler("orders.create")`：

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
    // 1. 变更聚合状态并将领域事件暂存进 uow
    // 2. 在同一 SQL 事务中持久化聚合 + 刷新外箱
    let _, oe = kboot_orm::flush_uow_outbox(tx.db, uow);
    if !oe.is_ok() { return OrderView { .. }, oe; }
    let ce = kboot_orm::tx_guard_commit(tx);
    return to_view(cmd), ce;
}
```

命名规范由 `kboot audit` 自动强检：命令采用 `dotted.snake_case` 祈使动词（`"orders.create"`），查询采用读动作（`"orders.get"`），领域事件采用过去时（`"orders.created"`）。

### 9.3 防溢出 `Money` 与乐观锁 CAS（`OptimisticLock.tla`）

- **`kboot_ddd::Money`（`kboot_ddd.k:425`）**：以 `i64` 最小货币单位（分）搭配定长 `u8[..3]` ISO-4217 币种代码存储。`kboot_ddd::money_add` 与 `kboot_ddd::money_sub` 拒绝跨币种运算并检查 64 位有符号整数溢出，彻底消灭 IEEE-754 浮点精度漂移。
- **`kboot_ddd::AggregateMeta` + `kboot_orm::db_cas_version`（`kboot_orm.k:1309`）**：每个聚合内嵌 `version: i64`，更新时执行：
  ```sql
  UPDATE orders SET ..., version = version + 1
  WHERE id = ? AND version = ?
  ```
  若 `sqlite_changes(db.handle) == 0`，说明并发写者抢先提交，KBoot 立即返回 `ERR_CONCURRENCY`（自动映射为 HTTP `409 Conflict`）。`OptimisticLock.tla` 穷举证明 `NoLostUpdate` 与 `MonotonicVersion`：两个同时读到 `version = 7` 的并发结账绝不可能双双成功。

### 9.4 事务外箱（`OutboxRelay.tla`）

**双写灾难**：先写数据库再调 HTTP/KMQ 发事件存在无法闭合的崩溃窗口——数据库提交后发消息前崩溃会丢事件；先发消息再写库失败则产生幽灵事件。

**KBoot 原子保证**：
1. 在同一个 `TxGuard` 事务内落盘聚合变更并调用 `kboot_orm::flush_uow_outbox(tx.db, uow)` 将暂存事件写入 `_kboot_outbox`（`status = 'pending'`）；
2. 仅当 `kboot_orm::tx_guard_commit(tx)` 成功，业务行与外箱行同时对外部可见；
3. 后台中继以原子租约领取并携带幂等键投递，完成后标为 `'sent'`。`OutboxRelay.tla` 证明 `NoPhantomPublish`（未提交事件永不可见）与 `EventuallyDelivered`（崩溃重启后已提交事件终将送达）。

---

## 第 10 章 · SQLite3 WAL 引擎、64 槽 LRU 与防漂移迁移

### 10.1 直调 `extern "sqlite3"` 与 256 连接 `DbPool`

`kboot-orm` 通过 K 零开销 C FFI 直调 `sqlite3_open_v2` / `sqlite3_prepare_v2` / `sqlite3_bind_*` / `sqlite3_step`，无 CGo 跳板、无 JNI 桥接。打开文件库时自动启用：
- `PRAGMA journal_mode = WAL;`（读写互不阻塞）
- `PRAGMA synchronous = NORMAL;`（WAL 模式下兼顾崩溃安全与免每提交 `fsync` 卡顿）
- `PRAGMA busy_timeout = 5000;` 搭配显式 `SQLITE_BUSY` 退避重试
- `PRAGMA foreign_keys = ON;`

### 10.2 为什么预编译缓存能跑出 `4.08M qps`

SQL 解析与字节码编译（`sqlite3_prepare_v2`）的 CPU 开销是执行已编译语句的 10–30 倍。每个 `kboot_orm::Db` 连接私有维护一张按 `(sql_hash, sql_bytes)` 索引的 **64 槽 LRU 预编译缓存**：
- 命中时仅执行 `sqlite3_reset` + `sqlite3_clear_bindings` 直接步进，**零堆分配**，点查吞吐达 `4.08M qps`；
- 淘汰旧槽位时立即 `sqlite3_finalize`，保证语句句柄内存严格有界；
- 关闭连接池时遍历清理全部槽位，零句柄泄漏。

### 10.3 嵌套保存点（`NestedTxSavepoint.tla`）

复杂业务常需嵌套事务组合：例如结账主事务调用优惠券核销子流程，若核销失败只需回退子流程并降级原价结账，不应连累外层订单。`kboot_orm::db_savepoint(db, name)` 发射 `SAVEPOINT sp_N` / `RELEASE` / `ROLLBACK TO`，`NestedTxSavepoint.tla` 证明 `StrictLifoNesting` 与 `InnerRollbackPreservesOuter`：内层回滚精确撤销内层写入，绝不破坏外层未提交状态。

### 10.4 SHA-256 防漂移迁移与双阶段无损升级

生产库发布常栽在两类故障上：
1. **静默篡改历史迁移（`MigrationLedger.tla`）**：有人修改了已执行过的 `0002_orders.sql`。`kboot_orm::run_migration_checked`（`kboot_orm.k:1969`）在同一事务内执行 DDL 并落盘 SHA-256 校验和至 `_kboot_migration_checksums`。后续启动一旦发现校验和不一致或缺失，直接以 `migration_checksum_drift` **Fail-Closed 拒启**。多实例并发启动通过 `using var mlock = kboot_orm::migration_lock_guard_acquire(...)` 串行化。
2. **滚动发布 Schema 偏斜（`UpgradeRollback.tla`）**：v1 节点尚未下线就删列会瞬间打爆线上。KBoot 将在线演进建模为三阶段状态机（`expanding` → `verified` → `idle`，通过 `kboot_orm::upgrade_contract` 收敛或 `kboot_orm::upgrade_rollback_safe` 无损回滚），各节点启动校验 `kboot_orm::upgrade_check_reader_compat`，确保灰度与回滚期间零不兼容读取。

---

## 第 11 章 · 纯 K PostgreSQL v3 线协议、TLS 1.3 与多租户 RLS

### 11.1 零 `libpq`：纯 K 异步字节流线协议解剖

`kboot-orm` 直接在 K 非阻塞异步套接字上实现 PostgreSQL v3.0 线协议，彻底摆脱 `libpq` 动态库依赖与阻塞式 C 调用对事件循环的卡顿：

```
客户端 (纯 K)                                PostgreSQL 16 服务端
  │                                                   │
  ├── [00 00 00 08][04 D2 16 2F]  SSLRequest ────────►│  (8 字节固定探针)
  │◄─ 'S' (0x53)  同意加密 ───────────────────────────┤  ('N' 且 PG_SSL_REQUIRE 则立即断开)
  │                                                   │
  │══════════ TLS 1.3 握手 + SNI + 证书校验 ══════════│  (PgTlsHandshake.tla)
  │                                                   │
  ├── StartupMessage (0x00030000, user, db) ─────────►│
  │◄─ AuthenticationSASL ("SCRAM-SHA-256") ───────────┤
  ├── SASLInitialResponse (client-first-bare) ───────►│
  │◄─ AuthenticationSASLContinue (salt, iter) ────────┤
  ├── SASLResponse (client-proof, PBKDF2-SHA256) ────►│
  │◄─ AuthenticationSASLFinal (ServerSignature) ──────┤  (用 ct_eq 双向认证服务端!)
  │◄─ ReadyForQuery ('I' idle) ───────────────────────┤
```

**Fail-Closed TLS 模式（`PgTlsHandshake.tla`）**：`kboot_orm::pg_connect_tls_async`（`kboot_orm.k:6773`）支持 `PG_SSL_DISABLE` / `PG_SSL_PREFER` / `PG_SSL_REQUIRE`。在 `PG_SSL_REQUIRE` 下，只要服务端回 `'N'`（降级攻击）或 TLS 1.3 握手失败，套接字立刻关闭，**绝不在线路上发送哪怕 1 字节的 `StartupMessage` 或 SCRAM 凭据**（`NoCleartextOnRequire`）。

### 11.2 扩展查询流水线（`pg_exec_params_async`）

拼接 SQL 字符串是注入漏洞的头号元凶。`kboot_orm::pg_exec_params_async`（`kboot_orm.k:7015`）将 PostgreSQL 扩展查询协议打包为单次流水线写入：
1. 通过 `kboot_orm::pg_params_push(packed, val)`（`kboot_orm.k:6959`）编码长度前缀二进制参数——参数值以原始字节切片传输，**永远不经过 PostgreSQL SQL 词法分析器**；
2. 单次 flush 连续发送 `Parse('P')` + `Bind('B')` + `Describe('D')` + `Execute('E')` + `Sync('S')`（将 5 次往返压缩为 1 RTT）；
3. 异步流式读取 `DataRow*` 与 `ReadyForQuery`，等待数据库磁盘 I/O 时自动让出调度器。

### 11.3 代际围栏 `PgAsyncPool` 与取消安全 `PgAsyncTxGuard`

异步连接池暗藏两大致命竞态：
1. **陈旧租约重复归还（`PgAsyncPool.tla`）**：调用方超时放弃后槽位被他人复用，迟到的清理逻辑错误释放了新调用方的活连接。`kboot_orm::PgAsyncPool`（`kboot_orm.k:6402`）为每次借出烙上单调递增的 `slot_gen`，`pg_async_lease_release` 核验 `lease.slot_gen == slot.gen`，代际不符的迟到归还直接丢弃（`NoDoubleReturn`）。
2. **异步取消导致脏事务毒化连接池（`PgAsyncTxGuard.tla`）**：处理器刚 `BEGIN` + `INSERT` 就遭遇 `tasks::timeout` 或客户端断连，同步 `dispose()` 无法 `await` 发网络 `ROLLBACK`！
   - **`kboot_orm::PgAsyncTxGuard`（`kboot_orm.k:7059`）解法**：正常调用 `await pg_async_tx_commit(tx)` 或 `await pg_async_tx_rollback(tx)` 成功后标记 `active = false, dirty = false`；若因取消或早退触发 `dispose()` 时 `active == true`，立即将 `tx.dirty = true` 并经 `pg_async_lease_apply_tx(lease, tx)` **直接关闭并驱逐该物理套接字**，绝不把处于未决事务中的连接放回空闲池（`NoDirtySocketInIdlePool`、`CancelledTxAlwaysEvicted`），TCP `FIN` 会促使 PostgreSQL 内核立即回滚该事务。

### 11.4 多租户 `FORCE ROW LEVEL SECURITY`（`TenantPoolIsolation.tla`）

多租户 SaaS 中只要漏写一个 `WHERE org_id = ?` 就会引发跨租户泄密。KBoot 在 PostgreSQL 内核层构筑兜底防线：
- `kboot_orm::db_pool_bind_tenant(conn, scope)`（`kboot_orm.k:4576`）校验 `ProjectScope` 后执行事务级 `set_config('app.org_id', ..., true)` 等 GUC 绑定；
- 业务表开启 `ENABLE ROW LEVEL SECURITY` + `FORCE ROW LEVEL SECURITY`；
- 归还连接前 `kboot_orm::db_pool_reset_session`（`kboot_orm.k:4603`）强制回滚残余事务并清空 `app.*` 会话变量（或 `DISCARD ALL`），任何清洗失败一律销毁连接绝不复用（`TenantPoolIsolation.tla`：`NoCrossTenantLeak`）。

---

## 第 12 章 · 租约分布锁、两阶段配额预扣与 L1+L2 分层缓存

### 12.1 租约代际围栏 `DistributedLock`（`DistributedLock.tla`）

朴素的 `SETNX`/`DEL` 分布锁在进程卡顿下必然失效：A 的锁过期后 B 拿到锁，A 苏醒后一把 `DEL` 误删了 B 的锁。`kboot_orm::lock_acquire`（`kboot_orm.k:4261`）与 RAII `kboot_orm::lock_acquire_guard`（`kboot_orm.k:4330`）在原子表行中持久化 `(name, owner_token, lease_epoch, expires_at_ms)`：
- 只有过期行可被接管，接管时**严格递增 `lease_epoch`**；
- `kboot_orm::lock_release` 带条件 `WHERE name = ? AND owner_token = ? AND lease_epoch = ?`，陈旧持锁者永不可能误删新持锁者的锁，且可将 `lease_epoch` 透传给下游存储作写围栏（`MutualExclusion`、`NoStaleOwnerRelease`）。

### 12.2 两阶段 `QuotaReservation`（`QuotaReservation.tla`）

AI Token、GPU 秒数等长耗时计费绝不能等请求结束再扣减——10 个并发请求会同时读到 `used = 0` 导致超卖 10 倍。KBoot 内置原子 **预扣（Reserve）→ 结算（Settle）/ 释放（Release）**（`kboot_orm.k:5670-5850`）：
1. `kboot_orm::quota_reserve` 原子检查 `used + reserved + estimated <= limit` 并按 `res_id` 幂等写入带租约的预扣行；
2. 完成后 `kboot_orm::quota_settle` 按实际用量转入 `used` 并自动退还多预扣的余量；
3. 失败或超时取消由 `kboot_orm::quota_release`（或租约过期回收）归还额度。`QuotaReservation.tla` 证明 `BudgetNeverExceeded` 与 `ReservationConservation`。

### 12.3 代际失效 L1+L2 `LayeredCache`（`LayeredCacheInvalidation.tla`）

进程内 L1 缓存拥有纳秒级命中速度，但在权限吊销或跨节点更新后极易吐出“僵尸脏数据”。`kboot_realtime::LayeredCache`（`kboot_realtime.k:1316`）将 64 槽零堆定长 L1 数组（`entries: L1CacheEntry[64]`）与 Redis RESP2 L2 协同：
- 每个 L1 槽同时记录 `expires_at_ms` 与写入时的 `cache_epoch`；
- `kboot_realtime::layered_cache_get`（`kboot_realtime.k:1356`）仅在 `entry.epoch == cache.cache_epoch && entry.expires_at_ms > now_ms` 时命中 L1，否则立刻驱逐并穿透 L2 Redis 回填；
- 常规单键失效走 `kboot_realtime::layered_cache_invalidate`（同步删 L1 + L2 并可选 Redis Pub/Sub 广播）；
- 遇租户封禁或 `KPolicy` 策略吊销等高危事件，调用 `kboot_realtime::layered_cache_bump_epoch(cache)`（`kboot_realtime.k:1415`）以 **O(1) 单整数递增**瞬间作废进程内全部 L1 槽位，零扫描、零锁竞争（`NoStaleReadAfterInvalidate`、`NoRevokedEntryServedFromL1`）。

---

下一卷：**[第四卷 · 持久化队列、Saga 工作流与微服务弹性网格 →](part4-queues-workflows-mesh.md)**
