# `kboot-orm`：ACID 事务、嵌套 Savepoint、CAS 乐观锁与事务外箱中继

> **源码位置**：`packages/kboot-orm/kboot_orm.k`（L1205–L1337, L1869–L1880, L2097–L2370）  
> **形式化验证**：`specs/tla/OptimisticLock.tla`（NoLostUpdate）· `specs/tla/OutboxRelay.tla`（NoPhantomOutbox / PublishCommitAtMostOnce）

## 1. 事务与嵌套 Savepoint API

| 函数 / 方法 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `db.transaction()` | `transaction<Body>(db) -> DomainError` | 尾随代码块返回 `ok_err()` 时自动 `COMMIT`，否则自动 `ROLLBACK`（支持内层自动降级为 Savepoint） |
| `db_begin` / `db_commit` / `db_rollback` | `db_begin(db) -> DomainError` | 手动显式事务控制原语 |
| `db_savepoint` / `db_release_savepoint` / `db_rollback_to` | `db_savepoint(db, name) -> DomainError` | 嵌套局部回滚点（`name` 经 `is_safe_sql_ident` 校验） |
| `db_cas_version` | `db_cas_version(db, table, meta&) -> DomainError` | 原子执行 `UPDATE <table> SET version=?, updated_at_ms=? WHERE id=? AND version=?` |
| `pg_params_push` / `pg_exec_params_async` / `pg_tls_exec_params_async` | `pg_exec_params_async(conn, sql, packed_params, rows&, timeout_ms) -> i64` | 无 SQL 注入风险的 PostgreSQL v3 异步扩展查询协议（`Parse`+`Bind`+`Execute`+`Sync`），支持任意长度参数与 TLS 1.3 加密通道 |
| `PgAsyncTxGuard`（`pg_async_tx_begin` / `commit` / `rollback` / `pg_async_lease_apply_tx`） | `using var tx = await pg_async_tx_begin(conn);` | 取消安全异步 PG 事务 RAII 守卫：早退/取消自动 `ROLLBACK`，回滚失败自动标脏并从 `PgAsyncPool` 驱逐（经 `PgAsyncTxGuard.tla` 验证） |

## 2. `db_cas_version` 乐观锁协议（`OptimisticLock.tla`）

`db_cas_version` 有 **3 条铁律**：
1. 目标表必须包含 `id`、`version`、`updated_at_ms` 三列。
2. 调用前必须先调用 `meta.touch()` 使 `meta.version > meta.loaded_version`，否则立即返回 `err_invariant("version_not_incremented", ...)`。
3. **自动提交 vs 显式事务**：在 autocommit 模式下 `db_cas_version` 自动推进 `meta.mark_persisted()`；在显式 `db.transaction()` 内，调用方必须在事务提交成功后再调用 `meta.mark_persisted()`，确保事务回滚时不污染内存 `loaded_version`。

```k
var stale_copy = meta;
let _ = meta.touch();
assert(kboot_orm::db_cas_version(db, "tenants", meta).is_ok()); // 1 -> 2 成功

let _ = stale_copy.touch();
let conflict = kboot_orm::db_cas_version(db, "tenants", stale_copy);
assert(!conflict.is_ok() && conflict.http_status() == 409); // 并发冲突 -> 409 Conflict
```

## 3. 事务外箱（Transactional Outbox）中继引擎（`OutboxRelay.tla`）

通过将 `UnitOfWork` 中的领域事件与业务写操作放在同一个 `db.transaction()` 中提交，彻底消灭“DB 已提交但消息丢了”或“DB 已回滚却发出幻影事件”的分布式双写漏洞：

| 函数 | 签名 | 围栏与状态语义 |
| :--- | :--- | :--- |
| `flush_uow_outbox` | `flush_uow_outbox(db, uow) -> i64, DomainError` | 将 UoW 全部暂存事件写入 `_kboot_outbox`（状态 `'pending'`），应在 `db.transaction()` 内调用 |
| `outbox_claim_next_bounded` | `outbox_claim_next_bounded(db, now_ms, lease_ms, max_attempts, ev&, pay&) -> bool, DomainError` | 原子认领下一条到期事件，递增 `lease_epoch` 与 `attempts` |
| `outbox_claim_next` | `outbox_claim_next(db, now_ms, lease_ms, ev&, pay&) -> bool, DomainError` | 默认无重试上限的快捷认领 |
| `outbox_mark_published` | `outbox_mark_published(db, ev) -> bool, DomainError` | 仅在 `lease_epoch` 仍匹配时标为 `'published'`，过期僵尸中继返回 `false` |
| `outbox_mark_failed` | `outbox_mark_failed(db, ev, max_attempts, now_ms, backoff_ms) -> bool, DomainError` | 失败退避重排；超过 `max_attempts` 进入 `'dead'` 死信状态 |
| `outbox_reclaim_expired_with_max` | `outbox_reclaim_expired_with_max(db, now_ms, max_attempts) -> i64, DomainError` | 回收崩溃中继节点遗留的过期租约 |
| `outbox_count_status` | `outbox_count_status(db, status) -> i64` | 统计 `'pending'` / `'inflight'` / `'published'` / `'dead'` 数量 |

```k
var ev = kboot_orm::ClaimedOutboxEvent { .. };
var payload: u8[>..] = [];
let got, cerr = kboot_orm::outbox_claim_next_bounded(db, kboot_ddd::now_ms(), 30000, 5, ev, payload);
if got && cerr.is_ok() {
    if publish_webhook(ev, payload[..]) {
        let _ = kboot_orm::outbox_mark_published(db, ev);
    } else {
        let _ = kboot_orm::outbox_mark_failed(db, ev, 5, kboot_ddd::now_ms(), 2000);
    }
}
```

- 上一篇：[kboot-orm · CRUD、QueryBuilder 与热备](kboot-orm-crud.html)
- 下一篇：[kboot-orm · TTL 缓存与租约围栏分布式锁](kboot-orm-cache-lock.html)
