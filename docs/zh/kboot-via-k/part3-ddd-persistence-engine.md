# 第三卷 · 战略 DDD、CQRS 总线与双引擎持久化

第二卷追踪了请求从 TCP 套接字到路由、校验与密码学边界的完整路径。本卷深入持久化内核与领域层：解析编译期如何约束四层 DDD 边界与 CQRS 分发、`db_cas_version` 在显式事务回滚时为何不能急于推进 `loaded_version`、SQLite3 64 槽 LRU 预编译缓存跑出 `4.08M qps` 的机制、纯 K PostgreSQL v3 扩展查询字节帧与 `PgAsyncTxGuard` 脏连接驱逐，以及跨进程分布锁、两阶段配额预扣和 L1+L2 代际缓存。

---

## 第 9 章 · 四层 DDD、编译期 CQRS 与事务外箱

### 9.1 由 `kboot audit` 静态强检的四层边界

在 `@Post` 控制器里直接调 `ctx.db.insert(...)` 会将 HTTP 协议解析、鉴权、业务不变量、事务边界和表结构耦合在同一个函数中——改一列数据库字段会拖垮接口测试，而在后台任务或 WebSocket 中复用同一写入逻辑又被迫复制粘贴事务代码。

KBoot 将业务工程严格切分为四层（由 `kboot audit` 在 CI 静态强检）：

```
  传输层                namespace kboot_routes::*
  (HTTP / WS / CLI)     仅负责 bind_and_validate 与 DomainError -> RFC 9457 映射。
                        严禁直接写 SQL、严禁在控制器内开启 Db/TxGuard 事务。
           │
           │ await kboot_ddd::dispatch_command<Out>(ctx, cmd)
           │ await kboot_ddd::dispatch_query<Out>(ctx, q)
           ▼
  应用层                namespace kboot_commands::*, namespace kboot_queries::*
  (用例编排 / CQRS)     独占 `using var tx = tx_guard_begin(ctx.db)` 事务边界，
                        协调聚合、仓储、队列入队与 UnitOfWork 外箱刷新。
           │
           ▼
  领域层                namespace kboot_models::*
  (纯业务不变量)        定长值类型（`Money`、`AggregateMeta`、`ProjectScope`），
                        纯函数零 I/O，微秒级单测。
           │
           ▼
  基础设施层            kboot_orm::*, kboot_queue::*, kboot_realtime::*
  (持久化与外部 I/O)    SQLite3 WAL、纯 K PG v3 线协议、外箱、分布锁、配额。
```

### 9.2 编译期 CQRS 分发与完整写侧剖析

基于反射的中介者框架会在启动期构造 `Map<TypeId, Box<dyn Handler>>`，每次派发都要把命令装箱到堆上再走虚表调用。`kboot_ddd::dispatch_command`（`packages/kboot-ddd/kboot_ddd.k:809`）与 `kboot_ddd::dispatch_query`（`kboot_ddd.k:814`）在编译期通过 `const for` 扫描 `namespace kboot_commands` 与 `namespace kboot_queries`，将 `@Command("orders.adjust_amount")` 直接特化为静态直调，零堆装箱。

下面是一段完整的写侧命令处理器，串联了防溢出 `Money`、`AggregateMeta`、乐观锁 CAS、事务外箱以及 `using var tx` 自动回滚：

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

    // 1. 重建聚合元信息并做币种与 64 位整数防溢出计算
    var meta = kboot_ddd::aggregate_reconstitute(cmd.id[..], cmd.expected_version, 0, 0, 0);
    let cur, ok_cur = kboot_ddd::money_new(loaded.amount_cents, "USD");
    let delta, ok_d = kboot_ddd::money_new(cmd.delta_cents, "USD");
    if !ok_cur || !ok_d {
        return kboot_models::Order { .. }, kboot_ddd::err_validation("money", "invalid currency");
    }
    let next_money, merr = kboot_ddd::money_add(cur, delta);
    if !merr.is_ok() { return kboot_models::Order { .. }, merr; }

    // 2. 递增版本（meta.version = meta.loaded_version + 1）并执行 CAS 更新
    kboot_ddd::aggregate_touch(meta);
    let cas_err = kboot_orm::db_cas_version(tx.db, "orders", meta);
    if !cas_err.is_ok() { return kboot_models::Order { .. }, cas_err; } // 版本过期直接返回 409

    // 3. 在同一 SQL 事务内将暂存事件刷入 `_kboot_outbox`
    let _, oerr = kboot_orm::flush_uow_outbox(tx.db, uow);
    if !oerr.is_ok() { return kboot_models::Order { .. }, oerr; }

    // 4. 原子提交；仅在提交成功后才推进内存中的 `meta.loaded_version`
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { return kboot_models::Order { .. }, cerr; }
    kboot_ddd::aggregate_mark_persisted(meta);
    return updated_order, kboot_ddd::ok_err();
}
```

### 9.3 `db_cas_version` 里的隐蔽事务回滚陷阱（`OptimisticLock.tla`）

查看 `packages/kboot-orm/kboot_orm.k:1309-1338` 的真实实现：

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
    // 关键细节：仅在 autocommit 模式下才立即推进 `loaded_version`！
    if orm_conn_active(db.handle) && orm_in_autocommit(db.handle) {
        kboot_ddd::aggregate_mark_persisted(meta);
    }
    return kboot_ddd::ok_err();
}
```

**为什么要专门判断 `orm_in_autocommit(db.handle)`？**
假设在一个显式事务里先执行了 `db_cas_version`（把行版本从 `v=1` 改到 `v=2`），随后同一事务的下一步写入失败导致整笔事务回滚，数据库行重新回到 `v=1`。如果 `db_cas_version` 在 `COMMIT` 前就抢先改写了内存中的 `meta.loaded_version = 2`，调用方重试时就会误以为数据库已经是 `v=2`，引发幽灵 `409 Conflict` 甚至掩盖更新丢失。将 `loaded_version` 推进延迟到真正提交之后，`OptimisticLock.tla` 才得以在回滚和重试下严守 `NoLostUpdate`。

### 9.4 事务外箱（`OutboxRelay.tla`）

写库与调 HTTP/MQ 发消息分属两个独立故障域：先提交数据库再发消息可能因崩溃丢失事件；先发消息再提交失败则产生幽灵事件。`kboot_orm::flush_uow_outbox(tx.db, uow)`（`kboot_orm.k:2099`）把暂存事件写入与业务表同库的 `_kboot_outbox` 表，仅当 `tx_guard_commit(tx)` 成功时两者同时对外可见；后台中继通过租约领取并携带事件 `id` 作 `Idempotency-Key` 投递，完成后标为 `'sent'`（`NoPhantomPublish`、`EventuallyDelivered`）。

---

## 第 10 章 · SQLite3 WAL 引擎、64 槽 LRU 与防漂移迁移

### 10.1 统一 256 槽连接池表（`g_orm_pool`）

SQLite3（`db_open_sqlite`）与同步 PostgreSQL（`db_open_postgres`）共用 256 槽静态表 `g_orm_pool[256]`（`kboot_orm.k:1078-1132`），对外只暴露 24 字节轻量句柄 `Db { handle: u64, driver: u8[..15] }`（`0` 代表已关闭，有效句柄为 `slot_idx + 1`）。SQLite 路径通过 `extern "sqlite3"` 直调原生动态库，零 C 胶水，打开文件库时自动启用 `WAL`、`synchronous = NORMAL`、`busy_timeout = 5000` 与 `foreign_keys = ON`。

### 10.2 64 槽 LRU 预编译语句缓存剖析（`4.08M qps`）

`sqlite3_prepare_v2` 的词法解析、语法分析与 VDBE 字节码生成约需 2–6 微秒，而直接步进已编译语句仅需 ~200 纳秒。每个 `SqliteConnSlot` 内部维护一张按 `(sql_hash, sql_bytes)` 索引的 **64 槽 LRU 缓存**：
1. **命中**（`kboot_orm::db_cache_hits` 递增）：直接调 `sqlite3_reset` + `sqlite3_clear_bindings` 并刷新 LRU 时间戳，**零堆分配、零 SQL 重解析**，索引点查可达 `4.08M qps`；
2. **未命中**（`kboot_orm::db_cache_misses` 递增）：编译新语句，若 64 槽已满则对最久未使用的空闲槽位执行 `sqlite3_finalize` 后覆盖，严格封顶单连接语句句柄内存；
3. **关闭连接**（`db_close`）：遍历 `sqlite3_finalize` 全部 64 槽后再 `sqlite3_close_v2`，避免 `SQLITE_BUSY` 句柄泄漏。

### 10.3 嵌套保存点（`NestedTxSavepoint.tla`）

当外层结账事务调用优惠券核销等可降级子流程时，子流程失败不应回滚整笔外层订单。`kboot_orm::db_savepoint(db, name)`（`kboot_orm.k:1247`）基于 `SqliteConnSlot.tx_depth` 发射 `SAVEPOINT` / `RELEASE` / `ROLLBACK TO`，`NestedTxSavepoint.tla` 证明严格 LIFO 嵌套（`StrictLifoNesting`）以及内层回滚绝不破坏外层未提交写入（`InnerRollbackPreservesOuter`）。

### 10.4 SHA-256 防漂移迁移与三阶段在线演进

1. **历史迁移防篡改（`MigrationLedger.tla`）**：`kboot_orm::run_migration_checked`（`kboot_orm.k:1969-2045`）在**同一事务**内执行 DDL 并分别落盘 `_kboot_migrations` 与 `_kboot_migration_checksums`。下次启动若检测到已应用版本缺失校验和（`migration_checksum_missing`）或校验和漂移（`migration_checksum_drift`），在打开 HTTP 监听前直接 Fail-Closed 拒启；多实例并发启动经 `using var mlock = kboot_orm::migration_lock_guard_acquire(...)` 互斥串行。
2. **滚动发布防 Schema 偏斜（`UpgradeRollback.tla`）**：`_kboot_schema_upgrades` 表以状态机管理在线演进：
   - **扩展（`expanding`）**：只增可空列/新表，保持 `min_reader_version = active_version` 使新旧版本节点同时兼容；
   - **验证（`verified`）**：完成数据回填与一致性校验；
   - **收缩（`kboot_orm::upgrade_contract`，`kboot_orm.k:5377`）**：仅允许 `WHERE phase = 'verified'`，原子推进 `active_version = target_version, min_reader_version = target_version, phase = 'idle', epoch = epoch + 1`；
   - **无损回滚（`kboot_orm::upgrade_rollback_safe`，`kboot_orm.k:5397`）**：从 `'expanding'` 或 `'verified'` 退回 `active_version`；节点启动调用 `kboot_orm::upgrade_check_reader_compat` 校验自身版本处于 `[min_reader_version, target_version]`。

---

## 第 11 章 · 纯 K PostgreSQL v3 线协议、TLS 1.3 与多租户 RLS

### 11.1 零 `libpq`：Fail-Closed TLS 1.3 与 SCRAM-SHA-256 握手

`kboot-orm` 直接在 K 非阻塞异步套接字上实现 PostgreSQL v3.0 线协议，既免除 `libpq` 动态库依赖，也避免阻塞式 C 调用卡死 `task_scope()` 调度器：

```
客户端（纯 K async fn）                           PostgreSQL 16 服务端
  │                                                        │
  ├── [00 00 00 08][04 D2 16 2F]  SSLRequest (8 字节) ────►│  (协议号 1234.5679)
  │◄─ 'S' (0x53) 同意加密 / 'N' (0x4E) 拒绝 ───────────────┤  PG_SSL_REQUIRE 下收到 'N' 立即 close()！
  │                                                        │
  │═══════════ 纯 K RFC 8446 TLS 1.3 握手 ═════════════════│  PgTlsHandshake.tla 证明
  │                                                        │
  ├── StartupMessage (len, 0x00030000, user, database) ───►│  PG_SSL_REQUIRE 下绝不明文发送
  │◄─ AuthenticationSASL ("SCRAM-SHA-256\0\0") ────────────┤
  ├── SASLInitialResponse ('p', client-first-bare) ───────►│
  │◄─ AuthenticationSASLContinue (r=nonce, s=salt, i=iter) ┤
  ├── SASLResponse ('p', PBKDF2-SHA256 client-proof) ─────►│
  │◄─ AuthenticationSASLFinal (v=ServerSignature) ─────────┤  使用 checkfree fn ct_eq 双向认证！
  │◄─ ReadyForQuery ('Z', len=5, 'I' idle) ────────────────┤
```

`kboot_orm::pg_connect_tls_async`（`kboot_orm.k:6773`）支持 `PG_SSL_DISABLE`（`0`）、`PG_SSL_PREFER`（`1`）、`PG_SSL_REQUIRE`（`2`）。在 `PG_SSL_REQUIRE` 下，`PgTlsHandshake.tla` 证明 `NoCleartextOnRequire`：对端回 `'N'`（降级攻击）或 TLS 1.3 握手失败立即断连，绝不泄露任何 `StartupMessage` 或 SCRAM 凭据字节。

### 11.2 扩展查询单 RTT 流水线字节解剖（`pg_exec_params_async`）

`kboot_orm::pg_build_extended_packed`（`kboot_orm.k:6965-7013`）把 5 条扩展查询消息拼进单块连续缓冲一次写出（从 5 RTT 压至 1 RTT）：

```
pg_build_extended_packed(sql, packed_params, wire) 写出的精确线字节：
┌──────────────────────────────────────────────────────────────────────────────┐
│ 'P' | be32(len) | 0x00 (匿名语句) | sql_utf8 | 0x00 | be16(0 参数 OID)        │ Parse
├──────────────────────────────────────────────────────────────────────────────┤
│ 'B' | be32(len) | 0x00 (portal) | 0x00 (stmt) | be16(0) | be16(nparams)      │ Bind
│     | [be32(len_1) | bytes_1] ... [be32(len_n) | bytes_n] | be16(0)          │
├──────────────────────────────────────────────────────────────────────────────┤
│ 'D' | be32(6)   | 'P' (portal) | 0x00                                        │ Describe
├──────────────────────────────────────────────────────────────────────────────┤
│ 'E' | be32(9)   | 0x00 (portal) | be32(0 = 不限行数)                          │ Execute
├──────────────────────────────────────────────────────────────────────────────┤
│ 'S' | be32(4)                                                                │ Sync
└──────────────────────────────────────────────────────────────────────────────┘
```

发送前与接收时的硬性保护：
- 拦截 SQL 中嵌入的 NUL 字节（`pg_has_nul(sql)`）；
- 逐项校验 `packed_params` 内的 `[be32(plen) | bytes]` 边界并封顶 PostgreSQL 协议 `i16` 参数上限（`nparams <= 32767`）；
- `kboot_orm::pg_exec_params_async`（`kboot_orm.k:7015`）流式读响应时设置 **16 MiB（`16,777,216` 字节）硬上限**，防止失控大查询打爆内存。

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

### 11.3 代际围栏 `PgAsyncPool` 与取消安全 `PgAsyncTxGuard`

1. **防陈旧租约重复归还（`PgAsyncPool.tla`）**：`kboot_orm::PgAsyncPool`（`kboot_orm.k:6402`，1,088 字节 Slab 含 32 槽 × 4 字 `[state, sock, lease_gen, reserved]`）每次借出递增 `lease_gen`，`pg_async_lease_release` 核验 `lease.slot_gen == slot.lease_gen`，代际不符直接丢弃，防止超时旧协程释放掉新协程正在用的物理套接字。
2. **取消安全事务回滚与脏套接字驱逐（`PgAsyncTxGuard.tla`）**：查看 `kboot_orm.k:7059-7142` 的真实析构路径：

```k
struct PgAsyncTxGuard {
    sock: i64 = -1,
    active: bool = false,
    committed: bool = false,
    rolled_back: bool = false,
    dirty_socket: bool = false,
    timeout_ms: i32 = 5000,
}

// 离开 using 作用域（含早退或 await 中途取消）时同步执行：
fn dispose(tx: PgAsyncTxGuard&) {
    if tx.active && !tx.committed && !tx.rolled_back && tx.sock > 0 {
        tx.active = false;
        tx.rolled_back = true;
        var out: u8[>..] = [];
        if pg_exec_simple(tx.sock, "ROLLBACK", out) < 0 {
            tx.dirty_socket = true;       // 对端卡死或断连 -> 标记毒化！
        }
    }
}

fn pg_async_lease_apply_tx(lease: PgAsyncLease&, tx: const PgAsyncTxGuard&) {
    if tx.dirty_socket || tx.active {
        lease.broken = true;              // 通知 PgAsyncPool 直接关闭并驱逐该套接字！
    }
}
```

四条退出路径全部闭合：正常 `pg_async_tx_commit` 成功则干净归还；`COMMIT` 失败时内部自动补发 `ROLLBACK`，若补发失败置 `dirty_socket = true`；早退或异步取消触发 `dispose(tx)`，先尝试同步 `ROLLBACK`，成功则连接可继续复用，失败则置 `dirty_socket = true` 并经 `pg_async_lease_apply_tx` 标记 `lease.broken = true`，由连接池关闭驱逐，绝不让处于未决事务中的脏套接字流向下一个请求（`CleanConnectionOnRelease`、`EvictOnDirtyRollback`）。

### 11.4 多租户 `FORCE ROW LEVEL SECURITY`（`TenantPoolIsolation.tla`）

应用层手写 `WHERE org_id = $1` 只要漏掉一处报表接口就会引发跨租户数据泄露。`kboot_orm::db_pool_bind_tenant(conn, scope)`（`kboot_orm.k:4576`）在事务内绑定事务级会话变量 `set_config('app.org_id', ?, true)` 等 GUC，配合表级 `ENABLE ROW LEVEL SECURITY` + `FORCE ROW LEVEL SECURITY` 由 PostgreSQL 内核兜底过滤；归还连接前 `kboot_orm::db_pool_reset_session`（`kboot_orm.k:4603`）回滚残余事务并清空 `app.*` 变量（或 `DISCARD ALL`），任何清洗失败一律销毁连接（`NoCrossTenantLeak`）。

---

## 第 12 章 · 租约分布锁、两阶段配额预扣与 L1+L2 分层缓存

### 12.1 租约代际围栏 `DistributedLock`（`DistributedLock.tla`）

朴素 `SETNX`/`DEL` 锁在进程停顿时会误删他人新锁。`kboot_orm::lock_acquire`（`kboot_orm.k:4261`）与 `kboot_orm::lock_acquire_guard`（`kboot_orm.k:4330`）在原子表行记录 `(name, owner_token, lease_epoch, expires_at_ms)`：接管过期锁时严格递增 `lease_epoch`，`lock_release` 带条件 `WHERE name = ? AND owner_token = ? AND lease_epoch = ?`，旧持锁者永不可能误删新锁，且可将 `lease_epoch` 透传下游作写围栏。

### 12.2 两阶段 `QuotaReservation`（`QuotaReservation.tla`）

针对 AI Token / GPU 时长等长耗时计费，KBoot 用原子 **预扣（Reserve）→ 结算（Settle）/ 释放（Release）**（`kboot_orm.k:5670-5850`）守住不变量 `used_units + SUM(active reserved_units) <= limit_units`：
1. `quota_reserve` 按 `res_id` 幂等预扣估算额（如 2,000 Token）；
2. 调用成功后 `quota_settle` 按实际消耗（如 1,350 Token）转入 `used` 并释放 650 余量；
3. 调用失败或超时取消由 `quota_release`（或租约到期回收）全额退还 2,000 额度（`BudgetNeverExceeded`、`ReservationConservation`）。

### 12.3 代际失效 L1+L2 `LayeredCache`（`LayeredCacheInvalidation.tla`）

`kboot_realtime::LayeredCache`（`packages/kboot-realtime/kboot_realtime.k:1308-1419`）用 64 槽零堆定长 L1 数组（`L1CacheEntry[64]`）协同 Redis RESP2 L2：
- `layered_cache_get` 仅当 `occupied && key 匹配 && entry.epoch == cache.cache_epoch && expires_at_ms > now_ms` 时命中 L1，否则驱逐旧槽并穿透 L2 Redis 回填当前 `cache_epoch`；
- 单键变更调用 `layered_cache_invalidate` 同步清 L1 + `DEL` L2 + 可选 Pub/Sub 广播；
- 遇租户封禁或策略吊销调用 `layered_cache_bump_epoch(cache)`，**1 次整数递增 O(1) 瞬时作废全部 64 个 L1 槽位**（`NoStaleReadAfterInvalidate`、`NoRevokedEntryServedFromL1`）。

### 12.4 第三卷反模式与排障清单

| 反模式 | 故障表现 | KBoot 正解 |
| :--- | :--- | :--- |
| 在 `kboot_routes::*` 内直接查库写库 | 破坏四层 DDD 分层（`kboot audit` 阻断 CI） | 通过 `kboot_ddd::dispatch_command` / `dispatch_query` 派发至应用层 |
| 在 `tx_guard_commit` 前提前调 `aggregate_mark_persisted` | 事务回滚后内存 `loaded_version` 漂移导致后续误报 409 | 显式事务中务必在 `tx_guard_commit` 成功后才推进 `loaded_version` |
| 生产环境配置 `PG_SSL_PREFER` | 中间人回复 `'N'` 即可将连接静默降级为明文 SCRAM | 生产一律配置 `kboot_orm::PG_SSL_REQUIRE` |
| 归还 `PgAsyncLease` 前漏调 `pg_async_lease_apply_tx` | `ROLLBACK` 失败的脏连接回池毒化下一条业务请求 | 归还前务必调用 `kboot_orm::pg_async_lease_apply_tx(lease, tx)` |
| 拼接 SQL 字符串而不是用 `pg_params_push` | SQL 注入漏洞且无法复用服务端执行计划 | 全部用户输入经 `kboot_orm::pg_params_push` + `pg_exec_params_async` 绑定 |

---

下一卷：**[第四卷 · 持久化队列、Saga 工作流与微服务弹性网格 →](part4-queues-workflows-mesh.md)**
