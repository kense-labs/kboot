# `kboot-ddd`: `DomainError` HTTP Mapping, `EventCollector` & `UnitOfWork`

> **Source**: `packages/kboot-ddd/kboot_ddd.k` (L152–L295, L560–L918)  
> **Role**: Maps domain errors deterministically to HTTP status codes and stages domain events inside `UnitOfWork` so database commits and outbox/listener fanout stay strictly atomic.

## 1. `DomainError` Constructors & HTTP Status Mapping

| Constructor | `ErrorKind` | HTTP | Combinators |
| :--- | :--- | :---: | :--- |
| `ok_err()` | `Ok` | `200` | `err.is_ok()`, `err.http_status()`, `err.format_json(out)` |
| `err_validation(field, msg)` | `Validation` | `422` | `err.and_then() { ... }` |
| `err_not_found(code, msg)` | `NotFound` | `404` | `err.or_else() { ... }` |
| `err_unauthorized(msg)` | `Unauthorized` | `401` | `err.tap_err() { e => ... }` |
| `err_forbidden(msg)` | `Forbidden` | `403` | `err.tap_ok() { ... }` |
| `err_conflict(code, msg)` | `Conflict` | `409` | `err.map_message(msg)` |
| `err_invariant(code, msg)` | `Invariant` | `422` | — |
| `err_concurrency(msg)` | `Concurrency` | `409` | — |
| `err_rate_limited(msg)` | `RateLimited` | `429` | — |
| `err_infra(code, msg)` | `Infra` | `500` | — |

## 2. `EventCollector` & `UnitOfWork` (`root struct`) API Reference

| API | Signature | Purpose |
| :--- | :--- | :--- |
| `collector_record` / `c.record` | `collector_record(c, event_type, agg_type, meta, corr, payload_json)` | Stage an event with correlation & aggregate version metadata |
| `uow_begin` / `u.begin` | `begin(u) -> DomainError` | Transition UoW from `Idle` to `Active` |
| `uow_stage_events` / `u.stage_events` | `stage_events(u, events) -> DomainError` | Move collected events into UoW outbox buffer |
| `uow_commit` / `u.commit` | `commit(u) -> DomainError` | Finalize UoW after DB commit succeeds |
| `uow_rollback` / `u.rollback` | `rollback(u) -> UnitOfWork&` | Discard all staged events on DB rollback |
| `uow_dispatch_listeners` / `u.dispatch_listeners` | `dispatch_listeners(u, ctx) -> i64` | Invoke matching `@EventListener` functions in `kboot_listeners::*` |

## 3. Atomic CAS + Outbox + Listener Recipe

```k
var events = EventCollector { .. };
var uow = UnitOfWork { .. };
let _ = meta.touch();
let _ = kboot_ddd::collector_record(events, "order.paid", "Order", meta, corr, payload_json);
let e_init = uow.begin().and_then() { uow.stage_events(events) };
if !e_init.is_ok() { return e_init; }

let tx_err = db.transaction() {
    kboot_orm::db_cas_version(db, "orders", meta).and_then() {
        let _, e_out = kboot_orm::flush_uow_outbox(db, uow);
        e_out
    }
};
if !tx_err.is_ok() { let _ = uow.rollback(); return tx_err; }
let _ = meta.mark_persisted();
let _ = uow.commit();
let _ = uow.dispatch_listeners(ctx);
```

- Previous: [EntityId & Money](kboot-ddd-values.html) · See also: [ORM Transactions & Outbox](kboot-orm-transactions.html)
