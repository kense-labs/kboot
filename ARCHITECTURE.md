# KBoot Architecture & First-Principles DDD Guidelines

## 1. Architectural Invariants

KBoot is designed around four non-negotiable engineering invariants:

1. **100% Pure K Across All Packages**: No custom `.c`, `.h`, or `.cpp` wrapper code is permitted under `packages/` (enforced by `make pure-k-check`). System libraries such as SQLite3 are bound directly through K's native `extern "sqlite3"` dynamic library mechanism (`dylibs_linux = ["sqlite3=libsqlite3.so.0"]` in `kboot_orm.build`), eliminating C compiler and header-SDK dependencies across macOS, Linux, and Windows.
2. **Acyclic Layered Dependency Graph**: `kboot-ddd` and `kboot-config` sit at the base with zero internal KBoot dependencies. Higher layers (`kboot-auth`, `kboot-validation`, `kboot-orm`, `kboot-realtime`, `kboot-queue`, `kboot-workflow`, `kboot-http`, `kboot-inertia`, `kboot-mesh`, `kboot-cli`) compose strictly upward into the `kboot` umbrella crate.
3. **Compile-Time Specialization Over Runtime Reflection**: Routes, schema DDL, input validation, JSON/form serialization, secret redaction, event listeners, background jobs, workflows, and OpenAPI 3.1.0 documents expand at compile time via K's typed `decorator` declarations and `const for` loops over `decorated<D, ...>` and `fields<T>`.
4. **Fail-Closed Concurrency Correctness**: Every stateful distributed protocol (job leases, workflow signals, transactional outbox relay, optimistic locking, job chains, distributed mutexes, circuit breakers, idempotency inbox) is anchored to an executable TLA+/TLC specification under `specs/tla/` and verified under live multi-process contention via `tests/kpm_cluster/`.

---

## 2. Strategic DDD Layering

Every KBoot application is organized into four strict layers:

1. **Domain Layer (`domain/<bounded_context>/`)** — Pure business invariants, `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, `@DomainEventMeta`, checked `Money`, `Specification`, and `@Policy` rules. Zero HTTP, transport, or SQL dependencies.
2. **Application Layer (`application/`)** — Use-case orchestration (`@CommandHandler`, `@QueryHandler`), `UnitOfWork` transaction boundaries, `EventCollector` → Transactional Outbox staging, durable workflows (`kboot_workflow`), and idempotent async jobs (`kboot_queue`).
3. **Infrastructure Layer (`infrastructure/`)** — Concrete persistence adapters (`kboot_orm` direct `extern "sqlite3"` WAL pool with 64-slot LRU statement cache & Savepoints, or Pure-K PostgreSQL v3 wire driver), realtime fan-out (`kboot_realtime` WebSocket/WsHub/WakeHub/Redis RESP2), cryptographic & identity adapters (`kboot_auth`), and microservices transport/governance (`kboot_mesh`).
4. **Interfaces Layer (`interfaces/`)** — Transport adapters: REST/RPC controllers (`@Get`/`@Post`/`@Put`/`@Patch`/`@Delete`), compile-time typed input validation (`kboot_validation`), Inertia.js v2 SPA pages (`kboot_inertia`), SSE & WebSocket endpoints, and CLI commands (`kboot_cli`).

---

## 3. Compile-Time & Runtime Guarantees

- **Zero-Reflection Validation & Serialization**: `kboot_validation::validate<T>` and `struct_to_json<T>` / `json_to_struct<T>` specialize per type at compile time; ASCII validation (`@Email`, `@Slug`, `@Uuid`, `@AlphaNum`) uses a 128-byte bitmask LUT for single-load-per-byte throughput.
- **Automatic Secret Redaction**: Any field decorated with `@Sensitive` is automatically masked as `"[REDACTED]"` by `format_safe_json<T>` and structured loggers.
- **Transactional Outbox Atomicity**: `kboot_orm::flush_uow_outbox(db, uow)` writes staged domain events inside the exact same ACID transaction as aggregate mutations; rolling back the DB transaction guarantees zero phantom events.
- **Adaptive Pure-K HTTP/1.1 Reactor**: `kboot_http` manages up to 512 concurrent Keep-Alive connections with per-peer idle timeout eviction (`keepalive_timeout_ms`), adaptive low-latency polling, RFC 9110 weak ETag `304`, `405 Method Not Allowed` with `Allow` header, OWASP security headers, and structured JSON access logging.
- **Enterprise Database Resilience**: `kboot_orm` pools up to 256 connections, caches 64 prepared statements per connection via LRU, automatically retries transient `SQLITE_BUSY` / `SQLITE_LOCKED` contention with backoff, guards dynamic SQL identifiers (`is_safe_sql_ident`), supports nested transactions via Savepoints, and detects schema tampering via checksum drift-checked migrations (`run_migration_checked`).
