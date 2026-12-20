# `kboot-ddd`: 10 Domain Decorators, Bounded Contexts & Aggregate State Machine

> **Package**: `packages/kboot-ddd/kboot_ddd.k` (920 LOC, 100% Pure K, zero HTTP/SQL dependencies)  
> **Role**: Infrastructure-free DDD modeling kernel providing 10 compile-time decorators, `AggregateMeta` dual-version concurrency tracking, composable `SpecResult` policies, and `ddd_manifest_json`.

## 1. The 10 Compile-Time DDD Decorators

| Decorator | Target | Signature | Purpose |
| :--- | :--- | :--- | :--- |
| `@BoundedContext` | `struct` | `@BoundedContext("billing", "1.0")` | Declare bounded context & contract version |
| `@Aggregate` | `struct` | `@Aggregate("Order", "billing")` | Mark aggregate root & owning context |
| `@Entity` | `struct` | `@Entity("OrderLine")` | Mark internal entity |
| `@ValueObject` | `struct` | `@ValueObject("Address")` | Mark immutable value object |
| `@DomainEventMeta` | `struct` | `@DomainEventMeta("order.paid", 1)` | Declare event schema & version |
| `@CommandHandler` | `fn` | `@CommandHandler("CreateOrder")` | Tag write-side command handler |
| `@QueryHandler` | `fn` | `@QueryHandler("GetOrder")` | Tag read-side query handler |
| `@EventListener` | `fn` | `@EventListener("order.paid")` | Register static listener in `kboot_listeners::*` |
| `@Policy` / `@Invariant` | `fn` | `@Policy("order", "refund")` | Tag domain rules & invariant guards |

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
