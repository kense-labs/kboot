# *KBoot via K*: Internals, Runtime Architecture & Formal Concurrency Proofs

> *"To use an abstraction reliably under production load, you must understand the exact bytes, state machines, and failure modes underneath it."*
>
> **Scope**: All 13 Pure-K packages (`packages/kboot*`), 34 TLA+ / TLC 2.19 formal specifications (`specs/tla/`), live 5-process `kpm` concurrency race storms, and 16 Pure-K microbenchmarks.  
> **Companion**: For quick API lookup see [Subpackage Manuals](../packages/kboot.md); for guided hands-on coding see the [9-Chapter Textbook](../tutorial.md).

---

## Why This Monograph Exists

Most web framework documentation teaches **API surface**: *add decorator X, call function Y, observe status 200*. That works until your service hits production—when a worker process pauses mid-GC or mid-network-stall, a stale `ACK` corrupts a batch counter, a late upstream timeout kills a recovering `HalfOpen` circuit breaker probe, a rolling deploy cuts an active HTTP/1.1 Keep-Alive stream in half, or a single missing `ROLLBACK` poisons a pooled PostgreSQL connection for the next tenant.

***KBoot via K*** takes the opposite approach—modeled directly after the first-principles engineering tradition of *CLR via C#*:

1. **Mental Model Before Syntax**: Every chapter starts with the hardware, OS, compiler, or distributed-systems constraint that forces a design choice. You will learn *why* KBoot forbids runtime reflection, *why* `Request` embeds a 2,048-byte inline buffer with a `body_ext_ptr` overflow slab, and *why* `PgAsyncTxGuard` marks a socket dirty when `ROLLBACK` fails.
2. **Zero Black Boxes (Byte-Level & Compiler-Level Anatomy)**: We show exact struct and atomic slab word layouts (`[0]..[56]`), the exact code generated after `const for`, `decorated<D, ...>`, and `wrap { await next() }` compile-time expansion, and wire-level protocol frames for HTTP/1.1, PostgreSQL v3, TLS 1.3, RFC 6455 WebSockets, and RFC 1952 Gzip.
3. **Failure-First Teaching & TLA+ Counterexample Forensics**: Every concurrency primitive is introduced through the exact interleaving that breaks a naive implementation—followed by the KBoot fencing guard and the TLC 2.19 state-space invariant that proves the bug impossible.
4. **Anchored to Live Source**: Every symbol and line reference in this monograph is checked automatically by `docs/site/verify_apis.py` against the live KBoot codebase during CI (`make ci-kact`).

---

## The Five First Principles of KBoot

Before reading Part I, keep KBoot's five architectural axioms in mind—every subsystem in all five parts derives from them:

| Axiom | Architectural Decision | Concrete Payoff |
| :--- | :--- | :--- |
| **1. Zero Runtime Reflection** | All routing, DDL, validation, DI (`@Injectable`), AOP (`@Traced`/`@Timed`/`@AuditLog`), jobs, workflows, and OpenAPI 3.1 expand via `const for` + `decorated<D, ...>` + `fields<T>` at compile time. | **~240 KB** stripped macOS ARM64 binary; **80.13M ops/s** Prefix8 route dispatch; zero cold-start classpath scanning. |
| **2. Deterministic Memory & RAII** | Stack-allocated fixed-cap strings (`u8[..N]`), `root struct` arena owners, lock-free atomic slabs, and LIFO `using var` / `dispose()` guards replace garbage collection. | Zero GC stop-the-world pauses; predictable tail latency; guaranteed rollback/close on normal exit, early error, or mid-`await` cancellation. |
| **3. Async-First + Explicit `*Sync`** | Primary decorators (`@Get`, `@CommandHandler`, `@Job`, `@WorkflowDef`, `@OnStart`, `@Provide`) target `async fn` over `task_scope()` structured concurrency; blocking escape hatches explicitly end in `*Sync`. | Non-blocking I/O by default with zero hidden thread-pool starvation and crystal-clear sync boundaries. |
| **4. 100% Pure-K Security Kernels** | Zero custom `.c`/`.h`/`.cpp` under `packages/` (`make pure-k-check`). Security hot loops are proven bounds-check-free by the K compiler (`checkfree fn`). | Identical compilation across macOS, Linux, and Windows with zero OpenSSL/libsodium wrapper debt. |
| **5. Fail-Closed Formal Verification** | Every stateful concurrent protocol is anchored to source lines (`anchors.sh`), frozen (`.frozen`), model-checked by TLC 2.19 (deadlock on, 100% action coverage), and attacked with planted mutants. | **34 TLA+ specs** + live 5-process `kpm` race storms + adversarial fuzzing (`make test-fuzz`) + soak/drain (`make test-soak`). |

---

## Monograph Reading Map (5 Parts · 18 Deep-Dive Chapters)

| Part | Title | Chapters & Core Internals Covered | Key TLA+ Specs Dissected |
| :--- | :--- | :--- | :--- |
| **[Part I](part1-runtime-memory-metaprogramming.md)** | **Execution Engine, Memory Model & Compile-Time Metaprogramming** | **Ch 1–4**: Native compilation pipeline (TCC JIT vs Clang AOT), `u8[..N]` vs `root struct` vs Atomic Slab byte layouts, `const for` & `wrap { await next() }` expansion, `@Injectable` DI DFS cycle guard, `task_scope()` & `using`/`dispose()` LIFO cancel unwind | `DiGraphResolution`, `AsyncTaskCancelDispose`, `GracefulLifecycle` |
| **[Part II](part2-network-protocols-security.md)** | **Network Reactor, Wire Protocols & Pure-K Cryptography** | **Ch 5–8**: Prefix8 routing (`80.13M ops/s`), 512-peer Keep-Alive pipeline & in-flight drain, `AsyncSseStream`/`AsyncChunkedStream`, RFC 1952 Gzip & zip-bomb cap, RFC 9457 `ProblemDetail`, 128B LUT validation (`32.11M ops/s`), `checkfree fn ct_eq`, 64-slot HMAC midstate, Argon2id, RFC 6238 TOTP fencing, multi-alg JWKS & TLS 1.3 rotation | `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `TotpReplayGuard`, `JwksKeyRotation`, `TlsCertRotation` |
| **[Part III](part3-ddd-persistence-engine.md)** | **Strategic DDD, CQRS Bus & Dual-Engine Persistence** | **Ch 9–12**: 4-layer DDD & zero-DB controllers, `dispatch_command`/`dispatch_query`, `Money` & `AggregateMeta` CAS, UoW + Outbox, SQLite3 WAL + 64-slot LRU cache (`4.08M qps`), PG v3 wire frames (`SSLRequest`, SCRAM-SHA-256, Extended Query `pg_exec_params_async`), `PgAsyncPool`, `PgAsyncTxGuard`, `FORCE RLS`, distributed locks & L1+L2 cache | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation`, `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` |
| **[Part IV](part4-queues-workflows-mesh.md)** | **Durable Queues, Memoized Workflows & Microservices Mesh** | **Ch 13–15**: `lease_epoch` zombie fencing, parent→child job chains, `JobLeaseGuard` cancel unwind, `task_scope()` `run_worker_pool` drain, memoized `wf_step`, zero-lost-wakeup `BEGIN IMMEDIATE` signals, Saga compensation & AI budget guards, 3-state `CircuitBreaker`, `Bulkhead`, `TokenBucket` conservation, Full-Jitter retry, `Idempotency-Key` & `WsHub` | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `AsyncWorkerPoolDrain`, `WorkflowSignal`, `WorkflowBudgetCancel`, `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` |
| **[Part V](part5-formal-verification-production.md)** | **34 TLA+ Formal Proofs, Counterexample Forensics & Production Diagnostics** | **Ch 16–18**: Fail-closed TLC methodology (anchors, `.frozen`, mutant kills), 5 real bug counterexample replays, 5-process `kpm` race storms, adversarial fuzzing, sustained soak/drain, W3C `traceparent` + `SpanGuard` + OTLP + Prometheus, and production troubleshooting runbook | Full 34-spec matrix & 5 live counterexample walkthroughs |

---

## How to Study This Monograph Effectively

- **If you are building your first production KBoot service**: Read **Part I** and **Part III** first—they establish the memory ownership rules, CQRS boundaries, and transaction/pool invariants that prevent 90% of subtle bugs.
- **If you are auditing KBoot for security or enterprise GA readiness**: Read **Part II (Ch 8)** and **Part V**—they trace every cryptographic boundary (`checkfree fn`, Argon2id, TOTP, JWKS, TLS 1.3) and walk through exact TLA+ counterexample traces and live multi-process race tests.
- **Keep a terminal open**: Every invariant and benchmark in this monograph is locally reproducible via `make ci-kact`, `make verify`, `make test-soak`, `make test-fuzz`, and `make bench`.

Start with **[Part I · Execution Engine, Memory Model & Compile-Time Metaprogramming →](part1-runtime-memory-metaprogramming.md)**
