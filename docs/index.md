# KBoot Documentation Hub

Welcome to the official documentation for **KBoot** (`kense-labs/kboot`) — the 100% Pure-K full-stack web, Domain-Driven Design (DDD), and microservices framework built on the [K programming language](https://github.com/kense-labs/klang).

Every document in this hub is written in plain Markdown that reads cleanly on GitHub and builds into this bilingual KUI site via [`docs/site/build.py`](site/README.md).

## Choose Your Learning Path

Start from the top and progress deeper as needed — beginner guides and the K Standard Library reference come first, while hardware-level internals (`《KBoot via K》`) sit at the end.

| Level / Goal | Start Here | What You Will Build / Learn |
|---|---|---|
| **1. Beginner · Run in 10 min** | [10-Minute Quick Start](quickstart.md) | Install `k`, check `kboot doctor`, scaffold a service, declare `@Table`/`@Post`, run `kboot dev` with hot reload |
| **2. Foundation · K Stdlib** | [K Standard Library Reference](stdlib/core-strings-collections.md) · [OS/JSON](stdlib/os-time-json-encoding.md) · [Async/Net/FFI](stdlib/async-net-crypto-ffi.md) | Core K language collections (`u8[..N]` / `u8[>..]` / `dictionary`), `std`/`os`/`time`/`json`/`base64`/`regex`, `tasks`/`net`/`crypto`/`tls`/`ffi`, and when to use stdlib vs KBoot |
| **3. Practical · Full-Stack** | [Complete KBoot Textbook (9 Chapters)](tutorial.md) | Progressive textbook from `import kboot.prelude;` and DDD modeling to ORM, Queues, Workflows, WebSockets, Inertia v2, and Microservices Mesh |
| **4. Core Strength · Native Formal Verification** | [01 Safety Ladder](formal-verification/safety-ladder-contracts.md) · [02 Loops & Prover](formal-verification/loops-recursion-and-advanced.md) · [03 3-Phase Gate & CI](formal-verification/k-verify-gate-and-ci.md) · [04 KBoot Kernels & TLA+](formal-verification/kboot-formal-architecture.md) | Zero-dependency built-in pure-K prover (`k verify` / `k claims`), `checkfree`/`abortfree`/`total`/`nowrap`, `requires`/`ensures`/`struct invariant`, Zero-TCB Houdini, finite-float Real, 3-phase `K_WITNESS`/`K_MUTANT`/`K_PROOF` gate, offline `--verify-cert`, and KBoot's 38 `checkfree fn` kernels |
| **5. Hands-On · Examples** | [5 Runnable Mini-Projects](examples.md) | `orders_api`, `taskboard_realtime`, `payout_saga`, `saas_console`, and the 5-process `kpm_cluster` with full syntax-highlighted K source |
| **6. Reference · APIs** | [All 13 Subpackages](#all-13-subpackages) | Decorators, structs, function signatures, and safety invariants for `kboot` + all 12 modular crates |
| **7. Distributed Proofs & Speed** | [34 TLA+ Proofs](verification.md) · [Pure-K Benchmarks](benchmarks.md) | 34 TLC 2.19 formal specs, 6 multi-process race storms, and 16 Pure-K microbenchmarks |
| **8. Advanced · Silicon Internals** | [《KBoot via K》 Deep-Dive Monograph (5 Parts · 21 Chapters)](kboot-via-k/index.md) | *CLR via C#*-grade compiler & hardware monograph: K self-hosted compiler design, 237 KB L2 footprint, 64B cache lines & false sharing, x86-64 TSO vs ARM64 atomics, 1M RPS pipelining, 1-line SHA-256, NVMe WAL, PG v3 1-RTT wire & 34 TLA+ forensics |

## Architecture & Visual Blueprints

- [Interactive Internals Lab (6 Live Simulators)](interactive-labs.md) — *K, Byte by Byte*-style interactive labs for 64B cache lines & false sharing, Prefix8 `u64` routing, LIFO coroutine `using` unwinds, 128B LUT validation, TLA+ `lease_epoch` zombie fencing, and K's 3-phase `k verify` proof gate.
- [Architecture & First-Principles DDD](architecture.md) — The 4 non-negotiable invariants, 4-layer DDD layout, 5 compile-time convention namespaces, and K memory ergonomics for backend services.
- [7 Architecture Diagrams](diagrams.md) — Interactive vector blueprints (auto-adapting to light/dark themes) covering package layering, compile-time namespaces, HTTP reactor, transactional outbox, queues/workflows, 5-process mesh, and TLA+ verification.

## All 13 Subpackages

| Layer | Package | Module | Role |
|---|---|---|---|
| **Umbrella** | [`kboot`](packages/kboot.md) | `kboot` / `kboot.prelude` | App settings, `bootstrap_app`, `serve_app`, `maintenance_tick`, unqualified decorators |
| **Kernel (Zero-Dep)** | [`kboot-ddd`](packages/kboot-ddd.md) | `kboot_ddd` | `@BoundedContext`, `@Aggregate`, checked `Money`, `AggregateMeta` CAS, `UnitOfWork`, `EventCollector`, `Specification`, `@Policy` |
| **Kernel (Zero-Dep)** | [`kboot-config`](packages/kboot-config.md) | `kboot_config` | `.env` + OS env layering, fail-fast `ConfigReport`, secret-redacting JSON `Logger`, O(1) Prometheus `Metrics`, `@Traced` AOP |
| **Security & Codec** | [`kboot-auth`](packages/kboot-auth.md) | `kboot_auth` | Pure-K SHA-256, cached-midstate HMAC/PBKDF2, HS256 JWT + key rotation, hash-only API keys, PATs, CSRF, OAuth 2.1 PKCE, signed URLs, RBAC |
| **Security & Codec** | [`kboot-validation`](packages/kboot-validation.md) | `kboot_validation` | Compile-time `@Required`/`@Email`/`@Slug`/`@Uuid`/`@PublicUrl`/`@Sensitive`, 128B LUT, zero-macro `fields<T>` JSON/Form codec, `Patch<T>`, RFC 422 |
| **Web & Persistence** | [`kboot-http`](packages/kboot-http.md) | `kboot_http` | 512-peer Keep-Alive HTTP/1.1 reactor & client, specificity-ordered `@Get`/`@Post`, `@Middleware`, `@Throttle`, OpenAPI 3.1.0, ETag 304, SSE |
| **Web & Persistence** | [`kboot-orm`](packages/kboot-orm.md) | `kboot_orm` | Direct `extern "sqlite3"` (256-conn pool, 64-slot LRU cache) + Pure-K PG v3, `@Table` DDL, Savepoints, drift-checked migrations, Outbox, TTL Cache, `DistributedLock` |
| **Realtime & SPA** | [`kboot-realtime`](packages/kboot-realtime.md) | `kboot_realtime` | RFC 6455 WebSocket handshake & framing, `WsHub` room broadcast, `PresenceRegistry`, Redis RESP2 client, `WakeHub` circular-ring SSE |
| **Realtime & SPA** | [`kboot-inertia`](packages/kboot-inertia.md) | `kboot_inertia` | Inertia.js v2 server protocol (`X-Inertia`, `409 Conflict` reload, `Partial-Data` / `Partial-Except`, validation errors, escaped HTML shell) |
| **Async & Durable** | [`kboot-queue`](packages/kboot-queue.md) | `kboot_queue` | `@Job`, `@Scheduled` 5-field Cron, monotonic `lease_epoch` fencing, `enqueue_unique`, `enqueue_chain_next`, batches, exponential backoff, DLQ replay |
| **Async & Durable** | [`kboot-workflow`](packages/kboot-workflow.md) | `kboot_workflow` | `@WorkflowDef`, memoized `wf_step`, atomic `BEGIN IMMEDIATE` signal wait/deliver, durable sleep timers, Saga compensation & terminal immutability |
| **Mesh & Tooling** | [`kboot-mesh`](packages/kboot-mesh.md) | `kboot_mesh` | `@Service`, `@RpcEndpoint`, lease-fenced `ServiceRegistry`, `CircuitBreaker`, typed JSON RPC client, cross-process `Idempotency-Key`, signed Outbox→Webhook Relay |
| **Mesh & Tooling** | [`kboot-cli`](packages/kboot-cli.md) | `kboot_cli` | `kboot dev` (`kpm` hot reload, multi-service `kboot.dev.kcl`, built-in Round-Robin proxy), `dev:*`, `new`, `make:*` DDD generators, `doctor` |
