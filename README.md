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
3. **Domain-Driven Design & Atomic Consistency in the Kernel**
   Strategic and tactical DDD (`@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, checked `Money`, `Specification`, `@Policy`) sit at the root of the dependency graph. `UnitOfWork` + `EventCollector` + `flush_uow_outbox` commit domain state mutations and domain events inside the exact same ACID transaction, backed by CAS optimistic locking, SQL Savepoints, and checksum drift-checked migrations.
4. **Formally Verified & Multi-Process Race-Tested Runtime**
   All 8 stateful concurrency and distributed protocols are exhaustively model-checked with **TLA+ / TLC 2.19 (28 invariants, fail-closed, 100% action coverage)** and verified live on a **5-process `kpm` microservices cluster** under 6 concurrent race storms. Built-in `kboot dev` (`kpm`-powered) provides selective hot reload, multi-service orchestration, and a Round-Robin dev proxy out of the box.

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

struct CreateOrderInput {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,
}

@Post("/v1/orders")
@Throttle(60, 60000)
@OpenApi("Create order", "Orders")
fn kboot_routes::create_order(ctx: AppCtx&, req: Request&, resp: Response&) {
    var input = CreateOrderInput { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: input.customer_email,
        amount_cents: input.amount_cents,
        status: "created",
    };
    let err = kboot_orm::insert_model(ctx.db, order);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }

    var jid: u8[>..] = [];
    let _, _ = kboot_queue::enqueue_unique(ctx.db, "default", "send_receipt", "{}", order.id[..], 0, 3, "", jid);
    kboot_http::resp_json_struct(resp, 201, order);
}

@Job("default", 3)
fn kboot_jobs::send_receipt(db: const Db&, ctx: AppCtx&, job: ClaimedJob, payload: const u8[:]) -> DomainError {
    let _ = db; let _ = ctx; let _ = job; let _ = payload;
    return kboot_ddd::ok_err();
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

```bash
# 1. Clone superproject with all 12 submodules
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot

# 2. Enforce Pure-K gate (0 C/C++ files), lock/audit deps, run all 17 K test suites, and build CLI
make all

# 3. Run 16 Pure-K native AOT microbenchmarks (-O3 --lto --cpu=native)
make bench

# 4. Run TLA+/TLC formal verification across all 8 specs (28 invariants, fail-closed)
make verify

# 5. Run live 5-process ./kpm microservices concurrency race E2E (3 x ledger + 2 x gateway)
make test-kpm-race

# 6. Run built-in kboot dev server E2E (single-app hot reload + multi-service kboot.dev.kcl cluster)
make test-dev-server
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
| `kboot_routes` | `@Get`, `@Post`, `@Put`, `@Patch`, `@Delete`, `@Route`, `@RequireAuth`, `@RequireRole`, `@Throttle`, `@CacheControl`, `@Deprecated`, `@OpenApi` | Specificity-ordered compile-time dispatch, automatic `bind_and_validate` & `resp_json_struct`, live `/openapi.json` (OpenAPI 3.1.0) & `/_routes` |
| `kboot_listeners` | `@EventListener("order.created")` / `@EventListener("*")` | Compile-time `UnitOfWork` domain event fan-out via `uow_dispatch_listeners` |
| `kboot_jobs` | `@Job`, `@Scheduled` | Auto-discovered queue workers (`run_worker_once`) and minute-deduplicated Cron tasks (`tick_scheduled_jobs`) |
| `kboot_workflows` | `@WorkflowDef` | Auto-discovered durable workflow execution (`dispatch_workflow`) |
| **AOP Wrappers** | `@Traced("label")`, `@TracedAsync("label")` | Zero-overhead `wrap { next() }` / `wrap { await next() }` instrumentation |

---

## Formal Verification & Multi-Process Concurrency Proofs

### 1. TLA+ / TLC 2.19 Model Checking (`specs/tla/` — 8 Specs, 28 Invariants)

Every spec is anchored to exact source lines (`anchors.sh`), exhaustively explored with TLC 2.19 (deadlock detection enabled, 100% action coverage, fail-closed `VERDICT: PASS`), and verified against planted mutants proving every invariant can fail:

| Spec | Protocol Verified | Key Safety Properties |
|---|---|---|
| [`JobQueueLease.tla`](specs/tla/JobQueueLease.tla) | Worker lease claims & crash recovery | Monotonic `lease_epoch` fencing, stale worker ACK/fail rejection, exact batch completion counters |
| [`WorkflowSignal.tla`](specs/tla/WorkflowSignal.tla) | Durable workflow signals & Sagas | Atomic `BEGIN IMMEDIATE` wait/deliver (zero lost wakeups), single consumption, Saga compensation preservation, terminal immutability |
| [`OutboxRelay.tla`](specs/tla/OutboxRelay.tla) | Transactional UoW Outbox relay | Commit/rollback atomicity, multi-relay lease fencing, zero phantom or double-published events |
| [`OptimisticLock.tla`](specs/tla/OptimisticLock.tla) | Aggregate CAS concurrency | `WHERE id = ? AND version = loaded_version` guarantees zero lost updates |
| [`JobChainHandoff.tla`](specs/tla/JobChainHandoff.tla) | Idempotent enqueue & job chains | `enqueue_unique` dedup, strict parent-before-child `waiting_chain → pending` handoff, zero premature child run on failure |
| [`DistributedLock.tla`](specs/tla/DistributedLock.tla) | Lease-fenced distributed mutex | Strict mutual exclusion, monotonic fencing epochs across release/re-acquire, zombie holder rejection |
| [`CircuitBreaker.tla`](specs/tla/CircuitBreaker.tla) | Microservices circuit breaker | Strict `HalfOpen` probe concurrency cap, `Open` fast-fail before cooldown, immediate re-open on probe failure, clean `Closed` counter reset |
| [`IdempotencyInbox.tla`](specs/tla/IdempotencyInbox.tla) | Cross-process Idempotency & Inbox | At-most-one side effect across OS processes, payload-hash conflict `422`, deterministic cached replay, zero phantom completion |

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
| **macOS** | ARM64 (Apple Silicon) | `k build -O3 --lto --cpu=native` | 17/17 K tests + 8/8 TLA+ + 6/6 `kpm` race + `dev` E2E | **~240 KB** |
| **Linux** | ARM64 (Ubuntu / UTM) | `k build -O3 --lto --cpu=native` | 17/17 K tests + 16/16 Pure-K benchmarks | **~285 KB** |
| **Windows 11** | x86_64 | `k build -O3` | 16/16 Pure-K benchmarks (`sqlite3.dll` dynamic link) | **~484 KB** |

---

## Documentation

- [`README.zh-CN.md`](README.zh-CN.md) — 简体中文完整文档
- [`ARCHITECTURE.md`](ARCHITECTURE.md) — Strategic DDD layering, compile-time guarantees, and runtime concurrency model
- [`AGENTS.md`](AGENTS.md) — Engineering invariants and verification checklist for contributors and AI coding agents
- [`examples/orders_api/main.k`](examples/orders_api/main.k) — End-to-end declarative decorator reference service

## License

MIT © Kense Labs
