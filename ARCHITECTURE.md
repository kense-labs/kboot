# KBoot Architecture & DDD Guidelines

## Strategic DDD Layering

Every KBoot application (such as `kspace/workspace/backend`) is organized into four strict layers:

1. **Domain Layer (`domain/<bounded_context>/`)** — Pure business invariants, `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, `@DomainEventMeta`, `Specification`, and `@Policy` rules. Zero HTTP or SQL dependencies.
2. **Application Layer (`application/`)** — Use-case orchestration (`@CommandHandler`, `@QueryHandler`), `UnitOfWork` transaction boundaries, `EventCollector` → Transactional Outbox staging, Durable Workflow definitions (`kboot_workflow`), and async Jobs (`kboot_queue`).
3. **Infrastructure Layer (`infrastructure/`)** — Concrete persistence adapters (`kboot_orm` SQLite3 WAL / PostgreSQL v3), realtime fan-out (`kboot_realtime` WakeHub / Redis), cryptographic & identity adapters (`kboot_auth`), external HTTP/Webhook bridges (`kboot_http::client_request`).
4. **Interfaces Layer (`interfaces/`)** — Transport adapters: REST/ONM controllers (`@kboot_http::Get/Post/Patch/Delete`), typed request validation (`kboot_validation`), Inertia pages (`kboot_inertia`), SSE endpoints, Remote MCP JSON-RPC, and CLI commands (`kboot_cli`).

## Compile-Time Guarantees (Laravel for Rust Parity)

- **Zero-Runtime-Reflection Validation**: `kboot_validation::validate<T>` expands at specialization time via `const for <Name, A, M> in decorated<..., T>`.
- **Automatic Secret Redaction**: Any field marked `@kboot_validation::Sensitive` is replaced with `"[REDACTED]"` by `format_safe_json<T>`.
- **Zero-Boilerplate Route & Schema Discovery**: Controllers decorate functions with `@kboot_http::Get("/...")`, models decorate structs with `@kboot_orm::Table("...")` + `@kboot_orm::Column(...)`.
- **Transactional Outbox Guarantee**: `kboot_orm::flush_uow_outbox(db, uow)` persists domain events in the exact same SQLite/PG transaction as aggregate state mutations.
