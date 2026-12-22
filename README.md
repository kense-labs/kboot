# KBoot — Pure-K Full-Stack DDD & Microservices Framework

[English](README.md) | [简体中文](README.zh-CN.md)

**KBoot** (`kense-labs/kboot`) is an enterprise-grade, **100% Pure-K** full-stack web, Domain-Driven Design (DDD), and microservices framework for the [K programming language](https://github.com/kense-labs/klang).

Built from **first principles** on top of K's native AOT compiler, compile-time typed decorators, and zero-GC memory model, KBoot unifies systems-level efficiency, declarative application ergonomics, and formally verified distributed correctness inside a single cohesive monorepo.

---

## Why KBoot? First-Principles Architecture

Modern backend engineering is routinely trapped in a false trade-off between **native performance**, **developer ergonomics**, and **distributed correctness**:

- High-level runtime frameworks trade memory, cold-start latency, and runtime reflection for productivity.
- Low-level systems toolkits demand manual routing, hand-rolled auth/validation, and fragile glue code for queues, outboxes, and multi-process coordination.
- Concurrency bugs—lost updates, zombie lock holders, duplicate webhook deliveries, and lost workflow signals—rarely surface in unit tests and fail silently in production.

KBoot eliminates this trade-off by deriving every layer from four foundational primitives:

1. **100% Pure K — Zero Custom C/C++ Wrapper Debt**
   Every crate under `packages/` is pure K source (`make pure-k-check` enforces `0` `.c`/`.h`/`.cpp` files). Cryptography (sliding-window SHA-256, cached-midstate HMAC/PBKDF2, HS256 JWT with zero-downtime key rotation), 128-byte LUT validation, the HTTP/1.1 Keep-Alive reactor, RFC 6455 WebSockets, PostgreSQL v3 wire framing, and direct `extern "sqlite3"` dynamic library bindings require **no C compiler and no vendor header SDK**—compiling identically on **macOS ARM64, Linux ARM64/x86_64, and Windows x86_64** into sub-500 KB native binaries.
2. **Compile-Time Typed Decorators — Zero Runtime Reflection**
   K's native `decorator` system, AOP `wrap { next() }` interceptors, and `const for` specialization over `decorated<D, ...>` and `fields<T>` expand routes (`@Get`, `@Post`), persistence schemas (`@Table`, `@Column`), input validation (`@Required`, `@Email`, `@Uuid`, `@Sensitive`), security gates (`@RequireAuth`, `@RequireRole`, `@Throttle`), jobs (`@Job`, `@Scheduled`), durable workflows (`@WorkflowDef`), and OpenAPI 3.1.0 specs completely at compile time. One import (`import kboot.prelude;`) unlocks bare decorator syntax with zero runtime metadata lookups.
3. **Async-First Concurrency & Deterministic `using` / `dispose()` Resource Safety**
   All primary decorators (`@Get`..`@Route`, `@AuthGuard`, `@RequireAuth`, `@RequireRole`, `@Throttle`, `@Middleware`, `@OpenApi`, `@Traced`, `@Job`, `@Scheduled`, `@WorkflowDef`, `@RpcEndpoint`) and `kboot::serve_app` (built on `task_scope()` `scope.spawn(..., max_concurrency)`) target `async fn` by default—while explicit synchronous escape hatches use the clean `*Sync` suffix (`@GetSync`, `@PostSync`, `@JobSync`, `@WorkflowDefSync`, `@TracedSync`, `RequestSync`, `ResponseSync`, `serve_app_sync`). Native cancellable `async fn` covers HTTP/1.1, Pure-K RFC 8446 TLS 1.3 + mTLS, streaming SSE/LLM, PostgreSQL v3 SCRAM-SHA-256 (`PgAsyncConn`), Redis RESP2 (`AsyncRedisClient` / `AsyncLayeredCache`), durable jobs, workflow signal waits, and cancel-safe `CircuitBreakerHandle` (`tasks::join2` / `tasks::timeout`). Idiomatic `using var` RAII guards (`Db`, `DbPool`, `PoolLease`, `TxGuard`, `StmtGuard`, `MigrationLockGuard`, `TcpSocket`, `TlsCertStore`, `JobLeaseGuard`, `WorkflowRunGuard`, `WsTunnelGuard`, `ThrottleLimiter`, `MetricsHandle`) guarantee LIFO cleanup across normal returns, early errors, and mid-`await` cancellations.
4. **Formally Verified (34 TLA+ Specs) & Live Multi-Process Race-Tested Runtime**
   All **34** stateful concurrency, compile-time `@Injectable` DI graph resolution, async-cancellation, HTTP/1.1 Keep-Alive drain, `@OnStart`/`@OnShutdown` lifecycle, `PgAsyncTxGuard`, TOTP MFA replay fencing, `TokenBucket` conservation, concurrent `@Job` worker pool drain, Bulkhead isolation, JWKS rotation, async PG pooling & TLS 1.3, and distributed protocols are exhaustively model-checked with **TLA+ / TLC 2.19** (base & large state spaces, source-line anchors, frozen invariant digests, deadlock detection, 100% action coverage, and planted mutant kills), complemented by compiler-proven `checkfree fn` zero-bounds-check security kernels across all 12 submodules, live **PostgreSQL 16 (FORCE RLS + async SCRAM-SHA-256)**, **Redis 8**, **KMQ**, **KFS (SigV4)**, sustained Keep-Alive/Gzip/drain/SSE soak (`make test-soak`), and a **5-process `kpm` cluster** under 6 concurrent race storms. Built-in `kboot dev` (`kpm`-powered) provides selective hot reload, multi-service orchestration, and a Round-Robin dev proxy out of the box.

---

## 30-Second Taste: Declarative Pure-K Service

With `import kboot.prelude;`, models, validation, routes, OpenAPI docs, rate limits, and background jobs compile into a single zero-reflection native binary:

```k
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_http;
import kboot_orm;
import kboot_queue;

@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("customer_email", "TEXT", false)
    customer_email: u8[..127] = "",

    @Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,

    @Column("status", "TEXT", false)
    status: u8[..31] = "created",
}

@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,
}

@Query("orders.get")
struct GetOrderQuery {
    id: u8[..63] = "",
}

// Application Layer — CQRS Write Side (owns `using var tx` & persistence)
@CommandHandler("orders.create")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: CreateOrderCmd) -> kboot_models::Order, DomainError {
    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: cmd.customer_email,
        amount_cents: cmd.amount_cents,
        status: "created",
    };
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let err = tx.db.insert(order);
    if !err.is_ok() { return order, err; } // `using` auto-rolls back!
    var jid: u8[>..] = [];
    let _, qerr = kboot_queue::enqueue_unique(tx.db, "default", "send_receipt", "{}", order.id[..], 0, 3, "", jid);
    if !qerr.is_ok() { return order, qerr; }
    return order, kboot_orm::tx_guard_commit(tx);
}

// Application Layer — CQRS Read Side
@QueryHandler("orders.get")
async fn kboot_queries::ask(ctx: const AppCtx&, q: GetOrderQuery) -> u8[>..], DomainError {
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, q.id[..], row);
    if !err.is_ok() { return [], err; }
    if !found { return [], kboot_ddd::err_not_found("order", q.id[..]); }
    return row, kboot_ddd::ok_err();
}

// Interface Layer — Thin Async-First HTTP Controllers (zero DB/ORM calls!)
@Post("/v1/orders")
@Throttle(60, 60000)
@OpenApi("Create order", "Orders")
async fn kboot_routes::create_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let order, err = await kboot_ddd::dispatch_command<kboot_models::Order>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, order);
}

@Get("/v1/orders/{id}")
@OpenApi("Get order by ID", "Orders")
async fn kboot_routes::get_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let q = GetOrderQuery { id: kboot_ddd::clip(req.param("id"), 63) };
    let row, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, q);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(200, row[..]);
}

@Job("default", 3)
async fn kboot_jobs::send_receipt(db: Db, ctx: const AppCtx&, job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db; let _ = ctx; let _ = job_id; let _ = payload;
    return true;
}

// Explicit sync escape hatch when needed: `@GetSync`, `RequestSync`, `ResponseSync`
@GetSync("/v1/fast-ping")
fn kboot_routes::fast_ping(ctx: AppCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = ctx; let _ = req;
    let _ = resp.json(200, "{\"ok\":true}");
}
```

See the full runnable service in [`examples/orders_api/main.k`](examples/orders_api/main.k).

---

## Modular Architecture (12 Independent Sub-Repositories + Umbrella Crate)

KBoot is strictly layered with an acyclic dependency graph (`kboot-ddd` and `kboot-config` sit at the base with zero internal dependencies). Every sub-package is published as an independent repository (`kense-labs/kboot-*`) mounted as a Git submodule under `packages/`:

```mermaid
flowchart TB
    APP["Umbrella Crate: kboot (prelude, bootstrap, reactor, maintenance_tick)"]
    CLI["kboot-cli (kpm dev server, generators, doctor)"]
    MESH["kboot-mesh (Registry, CircuitBreaker, RPC, Idempotency, Webhook Relay)"]
    HTTP["kboot-http (HTTP/1.1 Keep-Alive, Decorators, OpenAPI 3.1, Middleware)"]
    INERTIA["kboot-inertia (Inertia.js v2 SPA Protocol)"]
    RT["kboot-realtime (RFC 6455 WebSocket, WsHub, Presence, Redis RESP2, WakeHub)"]
    WF["kboot-workflow (Durable Steps, Atomic Signals, Sleep Timers, Sagas)"]
    Q["kboot-queue (Lease-Fenced Jobs, Chaining, Batches, DLQ, Cron)"]
    ORM["kboot-orm (SQLite3 extern + PG v3, Pool, LRU Cache, Savepoints, Outbox, Locks)"]
    VAL["kboot-validation (Compile-Time Validators, LUT, JSON/Form Codec, Patch&lt;T&gt;)"]
    AUTH["kboot-auth (SHA-256, HMAC/PBKDF2, HS256 JWT + Rotation, API Keys, OAuth PKCE)"]
    CFG["kboot-config (.env, Fail-Fast Validation, JSON Logger, Prometheus Histograms)"]
    DDD["kboot-ddd (Zero-Dep DDD Kernel: Aggregates, Money, UoW, Outbox Events, Policy)"]

    APP --> CLI & MESH & INERTIA & RT & WF & Q & HTTP
    MESH --> HTTP & ORM & AUTH
    INERTIA --> HTTP
    HTTP --> AUTH & VAL & CFG & DDD
    WF --> ORM & DDD
    Q --> ORM & DDD
    ORM --> DDD
    RT --> DDD
    VAL --> DDD
    AUTH --> DDD
```

| Sub-Repository | Mount Path | Module | Core Responsibilities |
|---|---|---|---|
| [kense-labs/kboot-ddd](https://github.com/kense-labs/kboot-ddd) | `packages/kboot-ddd` | `kboot_ddd` | Zero-dep DDD kernel: `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, `@CommandHandler`, `@QueryHandler`, `@Policy`, checked `Money`, `AggregateMeta` CAS locking, `EventCollector`, `UnitOfWork`, `Specification` |
| [kense-labs/kboot-config](https://github.com/kense-labs/kboot-config) | `packages/kboot-config` | `kboot_config` | Layered `.env` + OS env config, fail-fast `ConfigReport` (`config_require`), secret-redacting JSON logger, O(1) Prometheus counters/gauges + 8-bucket `LatencyHistogram` |
| [kense-labs/kboot-auth](https://github.com/kense-labs/kboot-auth) | `packages/kboot-auth` | `kboot_auth` | Pure-K 16-word sliding-window SHA-256, cached-midstate HMAC & in-register PBKDF2-SHA256, 128-byte LUT Base64URL, HS256 JWT (`jwt_verify_hs256_strict` with `iss`/`aud`/`leeway`, `jwt_verify_hs256_rotated` key rotation), SHA-256 hash-only `api_key_generate`/`api_key_verify`, PATs, CSRF, OAuth 2.1 PKCE S256, signed URLs, hierarchical RBAC |
| [kense-labs/kboot-validation](https://github.com/kense-labs/kboot-validation) | `packages/kboot-validation` | `kboot_validation` | Compile-time `@Required`, `@MinLen`, `@MaxLen`, `@Range`, `@Email`, `@Slug`, `@Uuid`, `@AlphaNum`, `@OneOf`, SSRF-hardened `@PublicUrl`, `@Sensitive`, `@JsonName`, `@JsonIgnore`; 128-byte ASCII bitmask LUT; zero-macro `fields<T>` JSON & form/query codec; tri-state `Patch<T>`; RFC 422 error bags |
| [kense-labs/kboot-http](https://github.com/kense-labs/kboot-http) | `packages/kboot-http` | `kboot_http` | Pure-K TCP HTTP/1.1 Keep-Alive reactor (adaptive spin-poll + idle connection eviction) & client; specificity-ordered `@Get`/`@Post`/`@Put`/`@Patch`/`@Delete`/`@Route`; `@RequireAuth`/`@RequireRole`/`@Throttle`/`@CacheControl`/`@Deprecated`/`@OpenApi`; live OpenAPI 3.1.0; `bind_and_validate`, RFC 9110 weak ETag `304`, `405` + `Allow`, OWASP security headers, structured JSON access logs, RFC 7578 multipart, CORS, SSE, O(1) `RateLimiter` |
| [kense-labs/kboot-orm](https://github.com/kense-labs/kboot-orm) | `packages/kboot-orm` | `kboot_orm` | Pure-K typed ORM via direct `extern "sqlite3"` (256-conn pool, 64-slot LRU prepared statement cache, `SQLITE_BUSY` retry) + Pure-K PostgreSQL v3 wire driver; `@Table`/`@Column`/`@PrimaryKey`/`@Indexed` DDL; `insert_model`/`find_by_id`/`paginate_model_json`; nested Savepoints (`db_savepoint`/`db_rollback_to`); SQL identifier guard; checksum drift-checked migrations (`run_migration_checked`); durable TTL Cache; lease-fenced `DistributedLock`; Outbox Relay |
| [kense-labs/kboot-realtime](https://github.com/kense-labs/kboot-realtime) | `packages/kboot-realtime` | `kboot_realtime` | Pure-K RFC 6455 WebSocket handshake (SHA-1) & live TCP framing (`ws_upgrade_request`/`ws_send_text`/`ws_recv_frame`), room broadcast `WsHub`, `PresenceRegistry`, Redis RESP2 client, fixed-ring `WakeHub` SSE fan-out |
| [kense-labs/kboot-queue](https://github.com/kense-labs/kboot-queue) | `packages/kboot-queue` | `kboot_queue` | `@Job` & `@Scheduled`, durable DB job queue with monotonic `lease_epoch` fencing, crash lease reclaim, idempotent `enqueue_unique`, atomic parent→child chaining (`enqueue_chain_next`), exponential backoff, atomic job batches, DLQ replay, 5-field Cron scheduler |
| [kense-labs/kboot-workflow](https://github.com/kense-labs/kboot-workflow) | `packages/kboot-workflow` | `kboot_workflow` | Durable checkpointed workflows: memoized `wf_step`, atomic `BEGIN IMMEDIATE` signal wait/deliver (zero lost wakeups), durable sleep timers, Saga compensation preservation, terminal state immutability |
| [kense-labs/kboot-inertia](https://github.com/kense-labs/kboot-inertia) | `packages/kboot-inertia` | `kboot_inertia` | First-class Inertia.js v2 server protocol (`X-Inertia`, `409 Conflict` asset reload, `Partial-Data` & `Partial-Except`, validation error bags, escaped HTML SPA shell) |
| [kense-labs/kboot-cli](https://github.com/kense-labs/kboot-cli) | `packages/kboot-cli` | `kboot_cli` | Developer CLI & built-in `kpm`-powered dev server (`dev` with selective hot reload, multi-service `kboot.dev.kcl` clusters, and built-in Round-Robin proxy; `dev:ps`, `dev:status`, `dev:logs`, `dev:restart`, `dev:stop`; `new`, `make:*` DDD generators, `doctor`, `version`) |
| [kense-labs/kboot-mesh](https://github.com/kense-labs/kboot-mesh) | `packages/kboot-mesh` | `kboot_mesh` | Microservices runtime & governance: `@Service`/`@RpcEndpoint`, lease-fenced `ServiceRegistry` + Round-Robin failover discovery, `CircuitBreaker` (`Closed → Open → HalfOpen` probe cap), typed JSON RPC client (`X-Trace-Id`, `Idempotency-Key`), cross-process `Idempotency-Key` store, HMAC-SHA256 signed Outbox→Webhook Relay & Consumer Inbox |
| **Umbrella Crate** (this repo) | `packages/kboot` | `kboot` | Composes all 12 packages via `kboot::configure()`, `import kboot.prelude;`, `bootstrap_app()`, `serve_forever()`, `maintenance_tick()`, full-stack E2E suites & benchmarks |

---

## Quick Start

In an application, run `k add --name kboot kense-labs/kboot --ref main` and `k lock`. Commit both package files. Import `kboot` for the public API or `kboot.prelude` for the prelude. The repository root and `packages/kboot` expose the same implementation.

Use `make deps` to populate the cache from committed locks. The build and test targets then use `--offline --locked`. Use `make lock` only for intentional dependency changes. Managed development builds enable runtime checks with `--debug`. The server tests use the sibling KPM checkout or `KPM_SOURCE` for installation and `KPM_BIN` for the cluster race.

`make verify` needs Z3, Java and TLC. It checks cache and throttle bounds against the pinned source files and exercises three independent counterexamples per proof. It also checks snapshot handle lifetime, image validity and eventual release for three and four workers. Every snapshot violation must appear in a completed traversal with an empty queue.

```bash
# 1. Clone superproject with all 12 submodules
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot
make deps

# 2. Enforce Pure-K gate (0 C/C++ files), audit locked deps, run all 13 package + 4 example + platform E2E suites, and build CLI
make all test-examples

# 3. Run live PostgreSQL 16 (FORCE RLS + async SCRAM-SHA-256) and live Redis 8 + KMQ + KFS E2E suites
make test-pg-rls
make test-live-infra

# 4. Run TLA+/TLC formal verification across the 34 existing specs and SnapshotRestore (base + large state spaces, fail-closed) — or run full local CI via KAct (`make ci-kact`)
make verify
make verify-large

# 5. Run live 5-process ./kpm microservices concurrency race E2E & built-in kboot dev server E2E
make test-kpm-race && make test-dev-server

# 6. Build & verify the 164-page bilingual documentation site (0 broken links, 1,832 exported symbols checked)
make site
```

### Built-in `kpm` Development Server & DDD Generators

```bash
# Environment health check
./build/kboot doctor

# Run a single service with 2 workers + built-in Round-Robin dev proxy + hot reload
./build/kboot dev --dir examples/orders_api --port 8000 --workers 2 --proxy 8080

# Run a multi-service cluster defined in kboot.dev.kcl with live logs & LB proxy
./build/kboot dev --dir tests/kpm_cluster --logs --proxy 19290 --proxy-service ledger

# Inspect & control a running dev cluster
./build/kboot dev:ps --dir tests/kpm_cluster
./build/kboot dev:status --dir tests/kpm_cluster --json
./build/kboot dev:logs --dir tests/kpm_cluster ledger --tail 50 -f
./build/kboot dev:restart --dir tests/kpm_cluster gateway
./build/kboot dev:stop --dir tests/kpm_cluster

# Scaffold projects and DDD building blocks
./build/kboot new acme-billing
./build/kboot make:aggregate billing Invoice
./build/kboot make:controller billing Invoices
./build/kboot make:job billing charge_card
./build/kboot make:workflow payout_saga
```

---

## Compile-Time Convention Namespaces

Import `kboot.prelude` once to register declarative components across 5 compile-time namespaces with zero runtime wiring:

| Namespace | Decorators | Compile-Time / Boot Effect |
|---|---|---|
| `kboot_models` | `@Table`, `@Column`, `@PrimaryKey`, `@Indexed`, `@Aggregate` | `kboot::bootstrap_app(db)` auto-generates DDL & indexes; typed `insert_model`, `find_by_id_json`, `paginate_model_json`, `delete_by_id` |
| `kboot_routes` | `@Get`..`@Route`, **`@AsyncGet`..`@AsyncRoute`**, `@RequireAuth`, `@RequireRole`, `@Throttle`, `@CacheControl`, `@Deprecated`, `@OpenApi` | Specificity-ordered sync & native async (`dispatch_async_routes` / `serve_async_loop`) dispatch, `bind_and_validate`, live `/openapi.json` (OpenAPI 3.1.0), `/docs`, `/sdk.ts` & `/_routes` |
| `kboot_listeners` | `@EventListener("order.created")` / `@EventListener("*")` | Compile-time `UnitOfWork` domain event fan-out via `uow_dispatch_listeners` |
| `kboot_jobs` | `@Job`, **`@AsyncJob`**, `@Scheduled` | Auto-discovered sync & cancel-safe async queue workers (`run_async_worker_once` + `JobLeaseGuard`) and minute-deduplicated Cron tasks (`tick_scheduled_jobs`) |
| `kboot_workflows` | `@WorkflowDef`, **`@AsyncWorkflowDef`** | Auto-discovered durable workflow execution (`dispatch_workflow` / `dispatch_async_workflow` + `wf_wait_signal_async`) |
| **AOP Wrappers** | `@Traced("label")`, `@TracedAsync("label")` | Zero-overhead `wrap { next() }` / `wrap { await next() }` instrumentation |

---

## Formal Verification & Multi-Process Concurrency Proofs

### 1. TLA+ / TLC 2.19 Model Checking (`specs/tla/` — 34 Specs, Base + Large State Spaces)

Every spec is anchored to exact source lines (`anchors.sh`), locked with `.frozen` digests, exhaustively explored with TLC 2.19 (deadlock detection enabled, 100% action coverage, fail-closed `VERDICT: PASS`), and verified against planted mutants proving every invariant can fail (see full 34-spec matrix in [`docs/verification.md`](docs/verification.md)):

| Spec | Protocol Verified | Key Safety Properties |
|---|---|---|
| [`JobQueueLease.tla`](specs/tla/JobQueueLease.tla) & [`JobChainHandoff.tla`](specs/tla/JobChainHandoff.tla) | Worker lease claims, dedup enqueue & parent→child job chains | Monotonic `lease_epoch` fencing, stale ACK rejection, strict parent-before-child handoff |
| [`WorkflowSignal.tla`](specs/tla/WorkflowSignal.tla) & [`WorkflowBudgetCancel.tla`](specs/tla/WorkflowBudgetCancel.tla) | Durable workflow signals, Sagas & AI/Agent budget guards | Zero lost wakeups, Saga compensation preservation, zero charges after cancel/revocation |
| [`OutboxRelay.tla`](specs/tla/OutboxRelay.tla) & [`OptimisticLock.tla`](specs/tla/OptimisticLock.tla) | Transactional UoW Outbox relay & aggregate CAS | Commit/rollback atomicity, multi-relay lease fencing, zero lost updates |
| [`DistributedLock.tla`](specs/tla/DistributedLock.tla) & [`TenantPoolIsolation.tla`](specs/tla/TenantPoolIsolation.tla) | Lease-fenced mutex & multi-tenant PG16 RLS `DbPool` | Strict mutual exclusion, zero cross-tenant session leak, dirty conn eviction, stale `lease_gen` rejection |
| [`NestedTxSavepoint.tla`](specs/tla/NestedTxSavepoint.tla), [`MigrationLedger.tla`](specs/tla/MigrationLedger.tla) & [`UpgradeRollback.tla`](specs/tla/UpgradeRollback.tla) | Savepoint propagation, SHA-256 migrations & Expand/Verify/Contract | `rollbackOnly` isolation, zero schema drift, single-writer migration lock, safe rolling rollback |
| [`QuotaReservation.tla`](specs/tla/QuotaReservation.tla), [`ServiceCredentialRotation.tla`](specs/tla/ServiceCredentialRotation.tla) & [`TlsCertRotation.tla`](specs/tla/TlsCertRotation.tla) | Two-phase quota ledger, KVault `OPS-01` key rotation & TLS 1.3 mTLS | `used + reserved <= Limit`, expired-key rejection, never-torn double-buffered cert snapshots |
| [`CircuitBreaker.tla`](specs/tla/CircuitBreaker.tla), [`IdempotencyInbox.tla`](specs/tla/IdempotencyInbox.tla) & [`StreamConsumerOffset.tla`](specs/tla/StreamConsumerOffset.tla) | Mesh CircuitBreaker, cross-process Idempotency & KMQ offset ledger | Bounded `HalfOpen` probes, at-most-once side effects, payload conflict `422` / consumer halt |
| [`WsHubLifecycle.tla`](specs/tla/WsHubLifecycle.tla) & [`LayeredCacheInvalidation.tla`](specs/tla/LayeredCacheInvalidation.tla) | WebSocket room hub & L1+L2 epoch-fenced cache | `conn_gen` fencing, zero stale/revoked reads after invalidation or remote epoch bump |
| [`AsyncTaskCancelDispose.tla`](specs/tla/AsyncTaskCancelDispose.tla) & [`AsyncFanoutTimeout.tla`](specs/tla/AsyncFanoutTimeout.tla) | Async `await` cancellation, LIFO `using` unwind & `tasks::timeout` fan-out | Zero resource leaks, at-most-once idempotent `dispose()`, `HalfOpen` probe never leaked on timeout |
| [`AsyncJobLeaseCancel.tla`](specs/tla/AsyncJobLeaseCancel.tla) & [`AsyncServerShutdownDrain.tla`](specs/tla/AsyncServerShutdownDrain.tla) | `@Job` `JobLeaseGuard` cancel & `AsyncServerHandle` graceful drain | Cancelled job lease never stranded `running`, zero accepts after drain, close requires `activeConns == 0` |
| [`AsyncKeepAliveDrain.tla`](specs/tla/AsyncKeepAliveDrain.tla), [`PgTlsHandshake.tla`](specs/tla/PgTlsHandshake.tla) & [`GracefulLifecycle.tla`](specs/tla/GracefulLifecycle.tla) | HTTP/1.1 Keep-Alive drain, PG TLS 1.3 handshake & `@OnStart`/`@OnShutdown` lifecycle | Zero keep-alive after drain, zero cleartext downgrade (`PG_SSL_REQUIRE`), listener strictly after `@OnStart`, `@OnShutdown` strictly after `activeConns == 0` |
| [`PgAsyncTxGuard.tla`](specs/tla/PgAsyncTxGuard.tla) & [`TotpReplayGuard.tla`](specs/tla/TotpReplayGuard.tla) | Cancel-safe async PG transaction guard & RFC 6238 TOTP MFA replay fencing | At-most-once commit/rollback, dirty socket eviction on failed rollback, zero same-window TOTP replay, single-use recovery codes |
| [`TokenBucketLimiter.tla`](specs/tla/TokenBucketLimiter.tla), [`AsyncWorkerPoolDrain.tla`](specs/tla/AsyncWorkerPoolDrain.tla) & [`DiGraphResolution.tla`](specs/tla/DiGraphResolution.tla) | Atomic `TokenBucket`, bounded `@Job` worker pool drain & `@Injectable` DI graph resolution | Strict `0..Capacity` conservation, zero claims after stop, zero DI cycles (`NoCycleAccepted`), `@Override` precedence |

### 2. Live 5-Process `./kpm` Concurrency Race Suite (`tests/kpm_cluster/`)

`make test-kpm-race` builds two microservices (`ledger-svc`, `gateway-svc`), launches a live 5-process cluster (`3 × ledger-svc` + `2 × gateway-svc`) under `kpm`, and validates 6 concurrent storms:

1. **CAS Optimistic Lock Debit Storm** — 60 concurrent debits across 3 OS processes → exact balance, `0` lost updates.
2. **Cross-Process Idempotency-Key Storm** — 30 concurrent + replay requests across 2 gateways → 3 ledgers → exact `1` debit, identical cached replay, `422` payload hash conflict.
3. **Lease-Fenced DistributedLock Storm** — concurrent critical sections across 3 OS processes → monotonic epochs `1..N`, `0` overlapping intervals.
4. **Multi-Process Job Queue Race** — 80 duplicate enqueues → 40 created / 40 deduped, drained by 3 competing workers → 40/40 exact-once execution.
5. **Signed Outbox Relay & Webhook Inbox Storm** — HMAC tamper `401` rejection, 30× duplicate signed webhook → `1` accepted, 2 competing Outbox relayers → exact 1-to-1 delivery.
6. **Live Process Kill Failover & Circuit Breaker Recovery** — `kpm stop ledger-0` → 10/10 Mesh failover; all 3 stopped → `503 circuit_open`; restarted → `HalfOpen → Closed`.

---

## Pure-K Performance & Cross-Platform Footprint

All 16 core subsystem microbenchmarks below run **100% Pure-K** code compiled with `k build -O3 --lto --cpu=native` (`make bench`) on Apple Silicon ARM64—zero custom C/C++ wrappers, zero GC pauses:

| Subsystem | Benchmark | Pure-K Throughput |
|---|---|---:|
| **Crypto & Auth** | `sha256_64kb` (16-word sliding-window Pure-K SHA-256) | **436.7 MB/s** |
| **Crypto & Auth** | `sha256_4kb` (16-word sliding-window Pure-K SHA-256) | **271.0 MB/s** |
| **Crypto & Auth** | `pbkdf2_5k` (in-register `u32[8]` Pure-K PBKDF2-SHA256) | **3.92M iter/s** |
| **Crypto & Auth** | `jwt_sign_verify` (cached-midstate HMAC + 128B LUT Base64URL) | **766.6K ops/s** |
| **Parse / Route / JSON** | `match_route_20_table` (Prefix8 compile-time route table) | **80.13M ops/s** |
| **Parse / Route / JSON** | `validate_struct` (128B ASCII bitmask LUT + `const for`) | **32.11M ops/s** |
| **Parse / Route / JSON** | `match_route_param` (zero-alloc parameterized route matcher) | **31.08M ops/s** |
| **Parse / Route / JSON** | `struct_json_rt` (zero-macro `fields<T>` Struct↔JSON roundtrip) | **11.38M ops/s** |
| **Parse / Route / JSON** | `http_req_parse` (single-pass direct-offset HTTP/1.1 parser) | **7.43M ops/s** |
| **Storage / Queue / RT** | `metrics_inc_64` (open-addressed O(1) Prometheus table) | **202.02M ops/s** |
| **Storage / Queue / RT** | `wakehub_publish` (fixed-capacity circular-ring SSE fan-out) | **78.74M ops/s** |
| **Storage / Queue / RT** | `sqlite_select_json` (`extern "sqlite3"` + 64-slot LRU stmt cache) | **4.08M qps** |
| **Storage / Queue / RT** | `cache_put_get` (durable SQLite WAL TTL cache) | **1.30M ops/s** |
| **Storage / Queue / RT** | `dist_lock_cycle` (lease-fenced distributed mutex cycle) | **630.0K ops/s** |
| **Storage / Queue / RT** | `queue_enqueue_claim_ack` (durable enqueue + lease claim + ack) | **210.2K ops/s** |
| **Storage / Queue / RT** | `json_100_rows` (100-row SQLite query → JSON array) | **123.6K qps** |

### Cross-Platform Native Binary Footprint (100% Pure K, Zero C Toolchain Required)

| Target Platform | Architecture | Build Command | Verification Gate | Stripped Binary Size |
|---|---|---|---|---:|
| **macOS** | ARM64 (Apple Silicon) | `k build -O3 --lto --cpu=native` | 13 pkg + 4 examples + PG16/Redis/KMQ/KFS E2E + 34/34 TLA+ + soak + `kpm` race + KAct CI | **~240 KB** |
| **Linux** | ARM64 (Ubuntu / UTM) | `k build -O3 --lto --cpu=native` | 17/17 K tests + 16/16 Pure-K benchmarks | **~285 KB** |
| **Windows 11** | x86_64 | `k build -O3` | 16/16 Pure-K benchmarks (`sqlite3.dll` dynamic link) | **~484 KB** |

---

## Documentation

- **Live Documentation Site**: [https://kense-labs.github.io/kboot/](https://kense-labs.github.io/kboot/) (250 bilingual pages, auto-deployed via `.github/workflows/pages.yml`)
- [`docs/interactive-labs.md`](docs/interactive-labs.md) — **Interactive Internals Lab** (6 *Byte-by-Byte*-style interactive simulators: 64B cache lines, Prefix8 `u64` routing, LIFO `using` unwind, 128B LUT, TLA+ `lease_epoch` fencing, and 3-phase `k verify` proof gate)
- [`docs/index.md`](docs/index.md) — Documentation Hub (progressive order: Quick Start → K Standard Library → 9-Chapter Textbook → Native Formal Verification → All 13 Subpackages → TLA+ & Benchmarks → Advanced Internals)
- [`docs/stdlib/core-strings-collections.md`](docs/stdlib/core-strings-collections.md) — **K Standard Library Reference** (`std`, `dictionary`, `os`, `time`, `json`, `base64`, `regex`, `tasks`, `net`, `crypto`, `tls`, `ffi`)
- [`docs/formal-verification/safety-ladder-contracts.md`](docs/formal-verification/safety-ladder-contracts.md) — **Native Mathematical Formal Verification** (4-chapter dedicated guide: `k verify` / `k claims`, 8-rung safety ladder, `nowrap` / `requires` / `ensures` / `struct invariant`, Zero-TCB Houdini, finite-float Real, 3-phase gate, offline `--verify-cert` & KBoot's 38 `checkfree fn` kernels)
- [`docs/kboot-via-k/index.md`](docs/kboot-via-k/index.md) — **《KBoot via K》** (Advanced 5-Part / 21-Chapter Compiler & Hardware Internals Monograph)
- [`README.zh-CN.md`](README.zh-CN.md) — 简体中文完整文档
- [`docs/roadmap.md`](docs/roadmap.md) — KBoot × Kense OS Roadmap & Delivery Matrix
- [`ARCHITECTURE.md`](ARCHITECTURE.md) — Strategic DDD layering, compile-time guarantees, and runtime concurrency model
- [`AGENTS.md`](AGENTS.md) — Engineering invariants and verification checklist for contributors and AI coding agents
- [`examples/orders_api/main.k`](examples/orders_api/main.k) · [`examples/taskboard_realtime/main.k`](examples/taskboard_realtime/main.k) · [`examples/payout_saga/main.k`](examples/payout_saga/main.k) · [`examples/saas_console/main.k`](examples/saas_console/main.k) — Runnable Pure-K reference mini-projects

## License

MIT © Kense Labs
