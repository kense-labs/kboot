# 第 12 章 · 四层 DDD、编译期 CQRS、`Money`、乐观锁 CAS 与事务外箱

在高性能系统里，严格的 DDD 分层常因“中介者开销、接口虚表跳转、DTO 堆分配”而被妥协。KBoot 通过编译期 `const for` 展开彻底消除了运行时派发损耗，既由 `kboot audit` 强检四层边界，又保持裸机直调性能。

---

## 12.1 四层边界与零装箱编译期 CQRS

```
  传输层        namespace kboot_routes::*          （仅 bind_and_validate，零 SQL、零 TxGuard）
       │  await kboot_ddd::dispatch_command / dispatch_query（编译期静态直调！）
       ▼
  应用层        namespace kboot_commands::*, kboot_queries::*  （独占 `using var tx` 事务）
       │
       ▼
  领域层        namespace kboot_models::*          （Money、AggregateMeta、纯业务不变量）
       │
       ▼
  基础设施层    kboot_orm::*, kboot_queue::*       （SQLite WAL、PG v3、外箱、分布锁）
```

`kboot_ddd::dispatch_command`（`packages/kboot-ddd/kboot_ddd.k:809`）与 `dispatch_query`（`kboot_ddd.k:814`）在编译期将 `@Command("orders.adjust_amount")` 静态绑定至 `@CommandHandler("orders.adjust_amount")`：

```k
@Command("orders.adjust_amount")
struct AdjustOrderAmountCmd {
    @Required id: u8[..63] = "",
    @Range(-10000000, 10000000) delta_cents: i64 = 0,
    expected_version: i64 = 0,
}

@CommandHandler("orders.adjust_amount")
async fn kboot_commands::adjust_order_amount(
    ctx: const AppCtx&, cmd: AdjustOrderAmountCmd
) -> kboot_models::Order, kboot_ddd::DomainError {
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    var uow = kboot_ddd::UnitOfWork { .. };
    let uerr = kboot_ddd::uow_begin(uow);
    if !uerr.is_ok() { return kboot_models::Order { .. }, uerr; }

    var meta = kboot_ddd::aggregate_reconstitute(cmd.id[..], cmd.expected_version, 0, 0, 0);
    let cur, ok_cur = kboot_ddd::money_new(loaded.amount_cents, "USD");
    let delta, ok_d = kboot_ddd::money_new(cmd.delta_cents, "USD");
    if !ok_cur || !ok_d { return kboot_models::Order { .. }, kboot_ddd::err_validation("money", "invalid currency"); }
    let next_money, merr = kboot_ddd::money_add(cur, delta);
    if !merr.is_ok() { return kboot_models::Order { .. }, merr; }

    kboot_ddd::aggregate_touch(meta);
    let cas_err = kboot_orm::db_cas_version(tx.db, "orders", meta);
    if !cas_err.is_ok() { return kboot_models::Order { .. }, cas_err; }

    let _, oerr = kboot_orm::flush_uow_outbox(tx.db, uow);
    if !oerr.is_ok() { return kboot_models::Order { .. }, oerr; }

    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { return kboot_models::Order { .. }, cerr; }
    kboot_ddd::aggregate_mark_persisted(meta);
    return updated_order, kboot_ddd::ok_err();
}
```

---

## 12.2 防溢出 `Money` 与 `db_cas_version` 事务回滚陷阱（`OptimisticLock.tla`）

- **`kboot_ddd::Money`（`kboot_ddd.k:425`）**：使用整数最小单位（`i64`）+ `u8[..3]` 币种，`money_add`/`money_sub` 拒绝跨币种运算并检查 64 位整数溢出，消除浮点误差。
- **`kboot_orm::db_cas_version`（`kboot_orm.k:1309-1338`）**：
  ```k
  if sqlite_changes(db.handle) == 0 {
      return kboot_ddd::err_concurrency("aggregate was modified concurrently (CAS version mismatch)");
  }
  // 仅在 autocommit 下立即推进 loaded_version！
  if orm_conn_active(db.handle) && orm_in_autocommit(db.handle) {
      kboot_ddd::aggregate_mark_persisted(meta);
  }
  ```
  在显式事务内，如果 `db_cas_version` 成功后后续步骤失败触发回滚，数据库行会退回旧版本；若此前抢先改写了内存中的 `loaded_version`，重试时将误判基线导致幽灵 409。延迟至 `tx_guard_commit` 成功后调 `aggregate_mark_persisted(meta)` 彻底消除该缺陷（`OptimisticLock.tla`：`NoLostUpdate`）。

---

## 12.3 事务外箱（`OutboxRelay.tla`）

双写数据库与 HTTP/MQ 存在无法闭合的崩溃窗口。`kboot_orm::flush_uow_outbox(tx.db, uow)`（`kboot_orm.k:2099`）在同一个 `TxGuard` 事务内将事件落盘至 `_kboot_outbox`，未提交行在快照隔离下不可见（`NoPhantomPublish`），已提交行由中继携幂等键投递直至 `'sent'`（`EventuallyDelivered`）。

---

下一章：**[第 13 章 · NVMe WAL 物理、MSB 指针标记、64 槽 LRU 与防漂移迁移 →](ch13-sqlite-wal-nvme-and-lru-cache.md)**
