# Architecture & First-Principles DDD

KBoot is engineered around **four non-negotiable invariants** that unify native performance, declarative developer ergonomics, and formally verified distributed correctness inside a single Pure-K monorepo.

![KBoot 13-Package Acyclic Architecture](diagrams/svg/kboot-layered-architecture.svg)

## 1. The Four Architectural Invariants

1. **100% Pure K Across All Packages (`make pure-k-check`)**
   Zero `.c`, `.h`, or `.cpp` files are permitted under `packages/`. Cryptographic primitives (`kboot-auth`), HTTP/1.1 Keep-Alive reactor (`kboot-http`), RFC 6455 WebSockets (`kboot-realtime`), PostgreSQL v3 wire framing, and direct `extern "sqlite3"` bindings (`kboot-orm`) compile natively across macOS ARM64 (~240 KB), Linux ARM64 (~285 KB), and Windows x86_64 (~484 KB) without a C wrapper SDK.
2. **Strict Acyclic Dependency Graph**
   `kboot-ddd` and `kboot-config` sit at the foundation with zero internal KBoot dependencies. Higher packages compose strictly upward into the `kboot` umbrella crate, and every subpackage is published as an independent repository (`kense-labs/kboot-*`) mounted as a Git submodule.
3. **Compile-Time Specialization Over Runtime Reflection**
   Routes, DDL migrations, input validators, JSON/Form codecs, secret redaction, domain event listeners, background jobs, workflows, and OpenAPI 3.1.0 documents expand statically at compile time via K's `decorator` system and `const for` loops over `decorated<D, ...>` and `fields<T>`.
4. **Fail-Closed Concurrency Correctness**
   Every stateful distributed protocol (job leases, job chains, workflow signals, transactional outbox relay, CAS optimistic locking, distributed locks, circuit breakers, idempotency inbox, WebSocket hub lifecycle) is anchored to an executable TLA+/TLC specification under `specs/tla/` and verified under live multi-process contention in `tests/kpm_cluster/`.

## 2. Strategic Four-Layer DDD Structure

Every production KBoot application separates concerns into four explicit layers:

| Layer | Typical Directory | Responsibilities | KBoot Packages Used |
|---|---|---|---|
| **Domain** | `domain/<bounded_context>/` | Pure business invariants, `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, checked `Money`, `Specification`, `@Policy`, `DomainError`. Zero HTTP or SQL dependencies. | `kboot-ddd` |
| **Application** | `application/` | Use-case orchestration (`@CommandHandler`, `@QueryHandler`), `UnitOfWork` boundaries, `EventCollector` → Outbox staging, durable workflows, idempotent async jobs. | `kboot-ddd`, `kboot-queue`, `kboot-workflow` |
| **Infrastructure** | `infrastructure/` | Persistence (`extern "sqlite3"` WAL pool + 64-slot LRU cache, PG v3), realtime fan-out (`WsHub`, `WakeHub`, Redis RESP2), cryptography & identity, service discovery & RPC. | `kboot-orm`, `kboot-realtime`, `kboot-auth`, `kboot-mesh`, `kboot-config` |
| **Interfaces** | `interfaces/` | Transport adapters: REST/RPC controllers (`@Get`/`@Post`), compile-time validation (`bind_and_validate`), Inertia.js v2 SPA pages, WebSocket/SSE endpoints, CLI commands. | `kboot-http`, `kboot-validation`, `kboot-inertia`, `kboot-cli` |

## 3. Compile-Time Convention Namespaces

![Compile-Time Convention Namespaces](diagrams/svg/compile-time-namespaces.svg)

Importing `kboot.prelude` gives unqualified access to decorators across **5 compile-time namespaces** plus **AOP wrappers**:

| Namespace | Decorators | Static Expansion Effect |
|---|---|---|
| `kboot_models` | `@Table`, `@Column`, `@PrimaryKey`, `@Indexed`, `@Aggregate` | `bootstrap_app(db)` emits `CREATE TABLE` & `CREATE INDEX` DDL; enables typed `insert_model`, `find_by_id`, `update_model`, `paginate_model_json`, `delete_by_id` |
| `kboot_routes` | `@Get`, `@Post`, `@Put`, `@Patch`, `@Delete`, `@Route`, `@UseMiddleware`, `@RequireAuth`, `@RequireRole`, `@Throttle`, `@CacheControl`, `@Deprecated`, `@OpenApi` (+ `*Sync`) | 3-pass specificity-ordered dispatch (static beats `{param}` beats wildcard), automatic `405` + `Allow`, live `/openapi.json` (OpenAPI 3.1.0) & `/_routes`; thin controllers dispatch to CQRS bus (zero DB access!) |
| `kboot_commands` | `@Command`, `@CommandHandler`, `@CommandHandlerSync` | Compile-time CQRS write side (`await kboot_ddd::dispatch_command<Out>(ctx, cmd)`) owning `using var tx`, CAS locking, and `UnitOfWork` Outbox flush |
| `kboot_queries` | `@Query`, `@QueryHandler`, `@QueryHandlerSync` | Compile-time CQRS read side (`await kboot_ddd::dispatch_query<Out>(ctx, q)`) owning read projections, pagination, and cache-aside queries |
| `kboot_middleware` | `@AuthGuard`, `@Middleware("name")`, `@MiddlewareSync("name")` | Async-First auth guards and named interceptors wired by `@UseMiddleware("name")` before route execution |
| `kboot_listeners` | `@EventListener("order.created")`, `@EventListener("*")`, `@EventListenerSync` | Compile-time post-commit `UnitOfWork` domain event fan-out via `uow_dispatch_listeners` |
| `kboot_jobs` | `@Job(queue, retries)`, `@Scheduled(cron, name)` | Auto-discovered lease-fenced queue workers (`run_worker_once`) and minute-deduplicated 5-field Cron tasks (`tick_scheduled_jobs`) |
| `kboot_workflows` | `@WorkflowDef(name, version)` | Auto-discovered durable checkpointed workflow runners (`dispatch_workflow`) |
| **AOP Wrappers** | `@Traced("label")`, `@TracedSync("label")` | Zero-overhead `wrap { next() }` / `wrap { await next() }` instrumentation |

## 4. K Memory & Value Ergonomics for KBoot Services

To keep services fast, memory-safe, and portable across both TCC JIT (`k test`) and Clang AOT (`k build`):

- **Top-level owned containers (`root struct`)**: Framework hubs and registries holding resizable buffers (`WsHub`, `PresenceRegistry`, `WakeHub`, `RateLimiter`, `Metrics`, `Config`, `UnitOfWork`) are `root struct`s. In K, a `root struct` must be owned by a local or module-level global variable—never nested inside another struct.
- **Flat fixed-capacity value structs**: DTOs and domain models (`u8[..63]`, `u8[..127]`, `i64`, `bool`) stay inline and value-copyable without heap fragmentation.
- **Trailing-block expressions**: Inside `db.transaction() { ... }` and `wf_step(...) { out => ... }`, return the expression value at the end of the block rather than using `return` (which returns from the enclosing function).
- **Compiler-proven `checkfree fn` kernels & zero-cost call-site logging**: Security-critical and hot-path functions across all 12 submodules (`ct_eq`, 128B ASCII LUT validators, `is_safe_sql_ident`, `is_safe_inertia_location`, `path_specificity`, `ws_is_valid_utf8`, `cron_parse_nonneg`, `cb_allow_token`, `hist_observe_us`, `clip`) are statically proven bounds-check-free via `checkfree fn` + `guard ... else`; `kboot-config`'s `Logger` captures `src_file()` / `src_line()` automatically with zero macros; and `kboot audit` statically enforces Pure-K, zero-`vendor/`, 4-layer DDD, and thin-controller CQRS boundaries.
- **Portable networking**: Always use `std::net` (`net::listen_tcp`, `net::accept`, `net::read`, `net::write_all`, `net::close`) rather than raw POSIX file descriptors.

See also the repository's concise architectural summary in [`ARCHITECTURE.md`](../ARCHITECTURE.md) and contributor invariants in [`AGENTS.md`](../AGENTS.md).
