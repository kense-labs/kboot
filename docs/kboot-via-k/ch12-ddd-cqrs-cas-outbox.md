# Chapter 12 · 4-Layer DDD, Compile-Time CQRS, `Money`, CAS & Transactional Outbox

Clean domain layering often gets abandoned in high-performance systems because developers fear mediator overhead, interface indirection, and DTO allocation tax. In KBoot, compile-time `const for` dispatch eliminates runtime indirection completely—letting you keep strict 4-layer DDD boundaries (enforced by `kboot audit`) while executing at bare-metal native speed.

---

## 12.1 4-Layer Architecture & Zero-Boxing Compile-Time CQRS

```
  Transport Layer       namespace kboot_routes::*       (bind_and_validate, 0 SQL, 0 TxGuard)
           │  await kboot_ddd::dispatch_command / dispatch_query (compile-time direct CALL!)
           ▼
  Application Layer     namespace kboot_commands::*, kboot_queries::*  (owns `using var tx`)
           │
           ▼
  Domain Layer          namespace kboot_models::*       (Money, AggregateMeta, pure invariants)
           │
           ▼
  Infrastructure Layer  kboot_orm::*, kboot_queue::*    (SQLite WAL, PG v3, Outbox, Locks)
```

`kboot_ddd::dispatch_command` (`packages/kboot-ddd/kboot_ddd.k:809`) and `kboot_ddd::dispatch_query` (`kboot_ddd.k:814`) resolve `@Command("orders.adjust_amount")` -> `@CommandHandler("orders.adjust_amount")` at compile time—zero `Map<TypeId, Box<dyn Handler>>`, zero heap boxing, zero indirect vtable jumps:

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

## 12.2 Checked `Money` & The `loaded_version` Rollback Trap (`OptimisticLock.tla`)

- **`kboot_ddd::Money` (`kboot_ddd.k:425`)**: Uses integer minor units (`i64`) + `u8[..3]` currency code. `money_add` / `money_sub` reject mismatched currencies and check signed 64-bit overflow before returning `DomainError`—zero IEEE-754 binary floating-point rounding drift.
- **`kboot_orm::db_cas_version` (`kboot_orm.k:1309-1338`)**:
  ```k
  if sqlite_changes(db.handle) == 0 {
      return kboot_ddd::err_concurrency("aggregate was modified concurrently (CAS version mismatch)");
  }
  // Only advance loaded_version immediately in autocommit mode!
  if orm_conn_active(db.handle) && orm_in_autocommit(db.handle) {
      kboot_ddd::aggregate_mark_persisted(meta);
  }
  ```
  **Why check `orm_in_autocommit(db.handle)`?** Inside an explicit `BEGIN` transaction, if `db_cas_version` succeeds (`v1 -> v2`) and a later statement in the same transaction fails and rolls back, the DB row reverts to `v1`. Advancing `meta.loaded_version` eagerly before `COMMIT` would desynchronize memory from storage on retry. Delaying `aggregate_mark_persisted(meta)` until after `tx_guard_commit` succeeds preserves exact version coherence (`OptimisticLock.tla`: `NoLostUpdate`).

---

## 12.3 Transactional Outbox (`OutboxRelay.tla`)

Dual-writing SQL + HTTP/Kafka creates an uncloseable crash window (lost event if crash occurs after SQL commit; phantom event if HTTP publish succeeds before SQL rollback). `kboot_orm::flush_uow_outbox(tx.db, uow)` (`kboot_orm.k:2099`) writes all staged events to `_kboot_outbox` inside the **same `TxGuard` SQL transaction**. Under snapshot isolation, uncommitted rows are invisible (`NoPhantomPublish`), and committed rows are relayed with `Idempotency-Key` until marked `'sent'` (`EventuallyDelivered`).

---

Next: **[Chapter 13 · NVMe WAL Physics, Pointer Tagging, 64-Slot LRU & Drift-Checked Migrations →](ch13-sqlite-wal-nvme-and-lru-cache.md)**
