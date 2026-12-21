# `kboot-ddd`: 12 Domain/CQRS Decorators, Compile-Time CQRS Bus & Aggregate State Machine

> **Package**: `packages/kboot-ddd/kboot_ddd.k` (100% Pure K, zero HTTP/SQL dependencies)  
> **Role**: Infrastructure-free DDD + CQRS modeling kernel providing 12 compile-time decorators (`@Command`, `@Query`, `@CommandHandler`, `@QueryHandler`, `@EventListener` + `*Sync` escape hatches), zero-reflection Async-First CQRS Bus (`dispatch_command` / `dispatch_query`), `AggregateMeta` dual-version concurrency tracking, composable `SpecResult` policies, and `ddd_manifest_json` / `cqrs_manifest_json`.

## 1. The 12 Compile-Time DDD & CQRS Decorators

| Decorator | Target | Signature | Purpose |
| :--- | :--- | :--- | :--- |
| `@BoundedContext` | `struct` | `@BoundedContext("billing", "1.0")` | Declare bounded context & contract version |
| `@Aggregate` | `struct` | `@Aggregate("Order", "billing")` | Mark aggregate root & owning context |
| `@Entity` | `struct` | `@Entity("OrderLine")` | Mark internal entity |
| `@ValueObject` | `struct` | `@ValueObject("Address")` | Mark immutable value object |
| `@DomainEventMeta` | `struct` | `@DomainEventMeta("order.paid", 1)` | Declare event schema & version |
| `@Command` | `struct` | `@Command("orders.create")` | Declare write-side CQRS command DTO |
| `@Query` | `struct` | `@Query("orders.get")` | Declare read-side CQRS query DTO |
| `@CommandHandler` / `@CommandHandlerSync` | `async fn` / `fn` | `@CommandHandler("orders.create")` | Async-First write handler in `kboot_commands::execute` (`*Sync` -> `execute_sync`) |
| `@QueryHandler` / `@QueryHandlerSync` | `async fn` / `fn` | `@QueryHandler("orders.get")` | Async-First read handler in `kboot_queries::ask` (`*Sync` -> `ask_sync`) |
| `@EventListener` / `@EventListenerSync` | `async fn` / `fn` | `@EventListener("order.paid")` | Register static listener in `kboot_listeners::*` |
| `@Policy` / `@Invariant` | `fn` | `@Policy("order", "refund")` | Tag domain rules & invariant guards |

## 1.1 Compile-Time Async-First CQRS Bus (Zero DB in HTTP Controllers)

HTTP controllers (`kboot_routes::*`) MUST stay thin — validate input, dispatch typed commands/queries through the compile-time CQRS bus, and map `DomainError` to HTTP status codes:

```k
// Application Write Side (`namespace kboot_commands`)
@CommandHandler("orders.create")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: CreateOrderCmd) -> OrderView, DomainError {
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    // ... persist aggregate, flush_uow_outbox, commit ...
}

// Interface Layer (`namespace kboot_routes`) — ZERO DB/ORM calls!
@Post("/v1/orders")
async fn kboot_routes::create_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let view, err = await kboot_ddd::dispatch_command<OrderView>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, view);
}
```

- `await kboot_ddd::dispatch_command<Out>(ctx, cmd)` / `await kboot_ddd::dispatch_query<Out>(ctx, q)` monomorphize directly to `kboot_commands::execute` / `kboot_queries::ask` at compile time (zero runtime lookup).
- Synchronous escape hatches: `dispatch_command_sync<Out>(ctx, cmd)` / `dispatch_query_sync<Out>(ctx, q)`.
- `kboot_ddd::cqrs_manifest_json(out)` exports all `@Command`, `@Query`, `@CommandHandler`, and `@QueryHandler` contracts as JSON for architecture governance.

## 2. `AggregateMeta` Dual-Version Lifecycle

```k
struct AggregateMeta {
    id: u8[..63] = "",
    version: i64 = 1,        // Pending target version in memory
    loaded_version: i64 = 0, // Last persisted DB version
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    deleted_at_ms: i64 = 0,
}
```

| API | Signature | Semantics |
| :--- | :--- | :--- |
| `aggregate_create` | `aggregate_create(prefix) -> AggregateMeta` | New aggregate (`version=1, loaded_version=0`) |
| `aggregate_reconstitute` | `aggregate_reconstitute(id, ver, c, u, d) -> AggregateMeta` | Hydrate from DB (`version=ver, loaded_version=ver`) |
| `aggregate_touch` / `m.touch` | `touch(m) -> AggregateMeta&` | Increment `version += 1` & update `updated_at_ms` before CAS |
| `aggregate_mark_persisted` / `m.mark_persisted` | `mark_persisted(m) -> AggregateMeta&` | Advance `loaded_version = version` **after** DB commit |
| `aggregate_soft_delete` / `m.is_deleted` | `aggregate_soft_delete(m) -> DomainError` | Set `deleted_at_ms` & bump version; reject double delete |
| `spec_ok` / `spec_fail` / `a.and(b)` / `a.or(b)` / `a.not(r)` / `a.to_error(f)` | `SpecResult` combinators | Compose readable business specifications |
| `ddd_manifest_json` | `ddd_manifest_json(out&)` | Export compile-time domain topology JSON |

- Next: [EntityId, Money & Trace IDs](kboot-ddd-values.html) · [DomainError & UnitOfWork](kboot-ddd-errors-uow.html)
- Textbook: [Chapter 3 · DDD Modeling](../tutorial/ch03-ddd-modeling.html)
