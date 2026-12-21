# Chapter 3: DDD Domain Modeling, Value Objects, Specifications & UnitOfWork

> **Goals**: Build an infrastructure-free domain layer with `kboot-ddd` — value objects (`EntityId`, `Email`, `Slug`, currency-safe `Money`), `DomainError` HTTP mapping & combinators, `SpecResult`, `AggregateMeta` dual-version state machine, and `EventCollector` + `UnitOfWork` + `@EventListener`.

## 3.1 Value Objects That Reject Invalid State at Construction

`kboot-ddd` sits at the bottom of the dependency DAG (zero HTTP or SQL imports), keeping domain rules 100% unit-testable in microseconds:

```k
let oid = kboot_ddd::entity_id_new("ord");
let email, email_ok = kboot_ddd::email_parse("  Alice@Kense.AI "); // normalized lowercase
let slug, slug_ok = kboot_ddd::slug_parse("kboot-billing-v2");

// Integer minor-unit Money prevents float rounding and cross-currency bugs
let price, _ = kboot_ddd::money_new(4900, "USD");
let tax, _ = kboot_ddd::money_new(392, "USD");
let total, err = price.add(tax); // 5292 USD

let eur, _ = kboot_ddd::money_new(100, "EUR");
let _, mismatch = price.add(eur); // ErrorKind.Invariant -> HTTP 422
assert(!mismatch.is_ok());
```

## 3.2 `DomainError` Taxonomy & Fluent Combinators

| Constructor | `ErrorKind` | HTTP Status | Typical Use |
| :--- | :--- | :---: | :--- |
| `ok_err()` | `Ok` | `200` | Success |
| `err_validation(field, msg)` | `Validation` | `422` | Bad input or DTO rule |
| `err_not_found(code, msg)` | `NotFound` | `404` | Missing aggregate |
| `err_unauthorized(msg)` | `Unauthorized` | `401` | Invalid/expired JWT |
| `err_forbidden(msg)` | `Forbidden` | `403` | Insufficient role or ACL |
| `err_conflict(code, msg)` | `Conflict` | `409` | Duplicate key / state conflict |
| `err_invariant(code, msg)` | `Invariant` | `422` | Violated domain rule |
| `err_concurrency(msg)` | `Concurrency` | `409` | CAS mismatch / stale lease |
| `err_rate_limited(msg)` | `RateLimited` | `429` | `@Throttle` exceeded |
| `err_infra(code, msg)` | `Infra` | `500` | I/O or network error |

Chain fallible steps cleanly with `and_then`, `or_else`, `tap_err`, and `tap_ok`:

```k
let err = validate_order(order)
    .and_then() { ctx.db.insert(order) }
    .and_then() { enqueue_receipt(ctx.db, order) };
```

## 3.3 `SpecResult` & `AggregateMeta` Dual-Version Lifecycle

`AggregateMeta` tracks both `loaded_version` (last persisted DB version) and `version` (pending in-memory target version):
1. `aggregate_create("ord")` sets `version = 1, loaded_version = 0`.
2. After initial `db.insert(...)`, call `meta.mark_persisted()` (`loaded_version = 1`).
3. On subsequent loads, call `aggregate_reconstitute(id, ver, c_ms, u_ms, d_ms)`.
4. Before updating, call `meta.touch()` (`version = 2 > loaded_version = 1`).
5. Persist with `kboot_orm::db_cas_version(db, "orders", meta)`. Inside an explicit transaction, call `meta.mark_persisted()` **only after commit succeeds** (verified by `specs/tla/OptimisticLock.tla`).

## 3.4 Async-First Compile-Time CQRS Bus + `EventCollector` + `UnitOfWork` + `@EventListener`

Write mutations live inside `@CommandHandler` (`namespace kboot_commands`) while HTTP controllers stay thin and only dispatch `@Command` / `@Query` messages:

```k
@EventListener("order.paid")
async fn kboot_listeners::on_order_paid(
    ctx: const AppCtx&, rec: kboot_ddd::DomainEventRecord, payload_json: const u8[:]
) {
    let _ = ctx; let _ = rec;
    let _ = kboot_realtime::ws_hub_broadcast_text(g_ws_hub, "orders:live", payload_json);
}

@Command("orders.mark_paid")
struct MarkOrderPaidCmd { order_id: u8[..63] = "" }

@CommandHandler("orders.mark_paid")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: MarkOrderPaidCmd) -> bool, DomainError {
    var meta = kboot_ddd::aggregate_reconstitute(cmd.order_id[..], 1, 0, 0, 0);
    let corr = kboot_ddd::correlation_new("human", "op@kense.ai", "billing");
    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };
    let _ = meta.touch();
    let _ = events.record("order.paid", "Order", meta, corr, "{\"status\":\"paid\"}");
    let e_stage = uow.begin().and_then() { uow.stage_events(events) };
    if !e_stage.is_ok() { return false, e_stage; }

    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let tx_err = kboot_orm::db_cas_version(tx.db, "orders", meta).and_then() {
        let _, e_out = kboot_orm::flush_uow_outbox(tx.db, uow);
        e_out
    };
    if !tx_err.is_ok() { let _ = uow.rollback(); return false, tx_err; }
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { let _ = uow.rollback(); return false, cerr; }
    let _ = meta.mark_persisted();
    let _ = uow.commit();
    let _ = kboot_ddd::uow_dispatch_listeners(uow, ctx);
    return true, kboot_ddd::ok_err();
}
```

## 3.5 Exercises

1. Implement a `Wallet::debit` method using `Money::sub` and `SpecResult` so overdrafts return `err_invariant("insufficient_funds", ...)`.
2. Prove in a `k test` file that rolling back `db.transaction()` followed by `uow.rollback()` leaves 0 rows in `_kboot_outbox` and triggers 0 `@EventListener` calls.

- Previous: [Chapter 2 · HTTP Routes, Auth & Validation](ch02-http-validation.html)
- Next: [Chapter 4 · ORM, Migrations, CAS & Outbox](ch04-orm-transactions.html)
- Reference: [kboot-ddd Decorators](../packages/kboot-ddd.html) · [Values](../packages/kboot-ddd-values.html) · [Errors & UoW](../packages/kboot-ddd-errors-uow.html)
