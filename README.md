# KBoot — Full-Stack DDD Web Framework for K

**KBoot** (`kense-labs/kboot`) is the K-language monorepo superproject inspired by [Laravel for Rust](https://laravel.com/rust), deeply architected around **Domain-Driven Design (DDD)**.

It composes **12 independent public sub-repositories** (`kense-labs/kboot-*`) mounted as Git submodules under `packages/`, alongside the umbrella `packages/kboot` crate, end-to-end tests, `./kpm` multi-process concurrency race cluster harness, performance benchmarks, and TLA+/TLC formal verification proofs.

## Monorepo & Sub-Repositories Architecture (12 Submodules + Umbrella Crate)

| Sub-Repository / Submodule | Mount Path | Module | Laravel-for-Rust Equivalent & DDD Role |
|---|---|---|---|
| [kense-labs/kboot-ddd](https://github.com/kense-labs/kboot-ddd) | `packages/kboot-ddd` | `kboot_ddd` | Deep DDD Kernel: `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, `@CommandHandler`, `@QueryHandler`, `@Policy`, checked `Money`, `AggregateMeta` optimistic locking, `EventCollector`, `UnitOfWork`, `Specification` |
| [kense-labs/kboot-config](https://github.com/kense-labs/kboot-config) | `packages/kboot-config` | `kboot_config` | `.env` parser, layered `Config`, secret-redacting JSON `Logger`, O(1) hash-indexed Prometheus counters/gauges/summaries |
| [kense-labs/kboot-auth](https://github.com/kense-labs/kboot-auth) | `packages/kboot-auth` | `kboot_auth` | Pure-K SHA-256, precomputed-midstate HMAC/PBKDF2-SHA256, Base64URL, fast-path HS256 JWT, Personal Access Tokens (`pat_*`), CSRF double-submit tokens, OAuth 2.1 PKCE S256 (`oauth_*`), Temporary Signed URLs (`signed_url_*`), Hierarchical Scope RBAC (`scopes_allow`), signed cookies, DDD Policy Gate |
| [kense-labs/kboot-validation](https://github.com/kense-labs/kboot-validation) | `packages/kboot-validation` | `kboot_validation` | `#[laravel::input]` equivalent: compile-time `@Required`, `@MinLen`, `@MaxLen`, `@Range`, `@Email`, `@Slug`, `@OneOf`, hardened SSRF `@PublicUrl`, `@Sensitive`, `@JsonName`, `@JsonIgnore`, zero-macro `fields<T>` Struct↔JSON & URL-encoded form/query codec, tri-state `Patch<T>`, RFC 422 bags |
| [kense-labs/kboot-http](https://github.com/kense-labs/kboot-http) | `packages/kboot-http` | `kboot_http` | Native TCP HTTP/1.1 Keep-Alive Server & Client, specificity-ordered `@Get`/`@Post`/`@Put`/`@Patch`/`@Delete`/`@Route`, `@RequireAuth`/`@RequireRole`/`@Throttle`/`@UseMiddleware`/`@CacheControl`/`@Deprecated`/`@OpenApi`, OpenAPI 3.1.0 generator, `bind_json`/`bind_query`/`bind_form`/`bind_and_validate`, weak ETag 304, RFC 7578 `parse_multipart`, static ETag server, security headers, CORS, SSE, O(1) `RateLimiter` |
| [kense-labs/kboot-orm](https://github.com/kense-labs/kboot-orm) | `packages/kboot-orm` | `kboot_orm` | Eloquent-inspired Typed ORM: `@Table`/`@Column`/`@PrimaryKey`/`@Indexed` auto-migration, typed hydration (`find_by_id`/`insert_model`/`update_model`/`delete_by_id`/`count_models`/`paginate_model_json`), `db_transaction`, SQLite3 WAL C FFI with 64-slot LRU stmt cache, durable TTL Cache (`cache_*`), lease-fenced `DistributedLock` (`lock_*`), pure-K PostgreSQL v3 wire driver, CAS locks, rollbackable migrations, lease-fenced Outbox Relay |
| [kense-labs/kboot-realtime](https://github.com/kense-labs/kboot-realtime) | `packages/kboot-realtime` | `kboot_realtime` | Pure-K RFC 6455 WebSocket handshake (SHA-1), live TCP `ws_upgrade_request`/`ws_send_text`/`ws_recv_frame`, room broadcast `WsHub`, `PresenceRegistry`, Redis RESP2 client, circular-ring `WakeHub` SSE fan-out |
| [kense-labs/kboot-queue](https://github.com/kense-labs/kboot-queue) | `packages/kboot-queue` | `kboot_queue` | `@Job` & `@Scheduled`, durable DB job queue with `lease_epoch` fencing, crash lease reclaim, idempotent `enqueue_unique`, atomic job chaining (`enqueue_chain_next`), exponential backoff, atomic job batches, DLQ replay, 5-field Cron scheduler |
| [kense-labs/kboot-workflow](https://github.com/kense-labs/kboot-workflow) | `packages/kboot-workflow` | `kboot_workflow` | Durable multi-step Workflows: memoized `wf_step`, atomic `BEGIN IMMEDIATE` signal wait/deliver, durable sleep timers, Saga compensation preservation, terminal immutability |
| [kense-labs/kboot-inertia](https://github.com/kense-labs/kboot-inertia) | `packages/kboot-inertia` | `kboot_inertia` | First-class Inertia.js v2 server protocol (`X-Inertia`, `409 Conflict`, `Partial-Data` & `Partial-Except`, validation errors, HTML SPA shell) |
| [kense-labs/kboot-cli](https://github.com/kense-labs/kboot-cli) | `packages/kboot-cli` | `kboot_cli` | Artisan-style CLI + built-in `kpm`-powered dev server (`dev` with hot reload & multi-service `kboot.dev.kcl`, `dev:ps`, `dev:logs`, `dev:restart`, `dev:stop`, `new`, `make:*`, `doctor`, `version`) |
| [kense-labs/kboot-mesh](https://github.com/kense-labs/kboot-mesh) | `packages/kboot-mesh` | `kboot_mesh` | Microservices Runtime & Governance (`v0.6.0`): `@Service`/`@RpcEndpoint`, lease-fenced `ServiceRegistry` + Round-Robin failover discovery, `CircuitBreaker` (`Closed → Open → HalfOpen` probe cap), typed JSON RPC client (`X-Trace-Id`, `Idempotency-Key`), multi-process `Idempotency-Key` store, HMAC-SHA256 signed Outbox→Webhook Relay & Consumer Inbox |
| **Umbrella Crate** (this repo) | `packages/kboot` | `kboot` | Composes all 12 submodules via `kboot::configure()`, `import kboot.prelude;`, 64-conn Keep-Alive reactor `serve_forever()`, `maintenance_tick()`, full-stack E2E tests & benchmarks |

## Quick Start

```bash
# Clone superproject with all 12 submodules
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot

# Lock, audit, run all 17 K test suites (incl. v0.2-v0.6 full-stack E2E & kboot-mesh), C FFI ASan/UBSan harness, and build CLI
make all

# Run native -O3 --lto --cpu=native microbenchmarks
make bench

# Run TLA+/TLC formal verification across all 8 concurrency & consistency specs (28 invariants)
make verify

# Run multi-process ./kpm microservices concurrency race-condition E2E (3 x ledger + 2 x gateway)
make test-kpm-race

# Run built-in kboot dev server E2E (multi-service kboot.dev.kcl + zero-config hot-reload)
make test-dev-server

# Built-in kpm-powered Development Server (parallel build, selective hot reload, live topology reload & log stream)
./build/kboot doctor
./build/kboot dev --dir examples/orders_api --port 8000 --workers 2 --proxy 8080 # multi-worker + built-in Round-Robin LB
./build/kboot dev --dir tests/kpm_cluster --logs --proxy 19290 --proxy-service ledger # multi-service + live logs + LB
./build/kboot dev --dir tests/kpm_cluster --once                    # background kpm cluster mode
./build/kboot dev:ps --dir tests/kpm_cluster
./build/kboot dev:status --dir tests/kpm_cluster --json
./build/kboot dev:logs --dir tests/kpm_cluster ledger --tail 50 -f
./build/kboot dev:restart --dir tests/kpm_cluster gateway
./build/kboot dev:stop --dir tests/kpm_cluster
./build/kboot dev:install-kpm                                       # build/install kpm supervisor

# Artisan-style DDD code generators
./build/kboot make:aggregate billing Invoice
./build/kboot make:job billing charge_card
./build/kboot make:workflow payout_saga
```

## Declarative Decorator Architecture (`v0.4.0`)

KBoot v0.4.0 leverages K's compile-time typed decorators (`decorator ... on fn/struct/field`), AOP `wrap { next() }` wrappers, and zero-overhead `const for` expansion over `decorated<D, namespace ...>` and `fields<T>` across 5 convention namespaces. Add `import kboot.prelude;` to write bare `@Get` / `@Post` / `@Table` / `@Required` / `@Throttle` / `@OpenApi` / `@Traced` / `@Job` with zero namespace prefix:

- **`namespace kboot_models`**: `@Table` / `@Column` / `@PrimaryKey` / `@Indexed` / `@Aggregate` -> `kboot::bootstrap_app(db)` auto-creates all tables & indexes; `insert_model`, `find_by_id_json`, `paginate_model_json`, `delete_by_id`.
- **`namespace kboot_routes`**: `@Get` / `@Post` / `@Put` / `@Patch` / `@Delete` / `@Route` + `@RequireAuth` / `@RequireRole` / `@Throttle` / `@CacheControl` / `@Deprecated` / `@OpenApi` -> specificity-ordered compile-time dispatch + live `/openapi.json` (OpenAPI 3.1.0) & `/_routes`, zero-macro `bind_and_validate` & `resp_json_struct` (`@JsonName` / `@JsonIgnore` / `@Sensitive`).
- **`namespace kboot_listeners`**: `@kboot_ddd::EventListener("order.created")` (or `"*"`) -> compile-time UoW domain event fan-out (`uow_dispatch_listeners`).
- **`namespace kboot_jobs`**: `@kboot_queue::Job` & `@kboot_queue::Scheduled` -> auto-discovered workers (`run_worker_once`) and minute-deduplicated Cron tasks (`tick_scheduled_jobs`).
- **`namespace kboot_workflows`**: `@kboot_workflow::WorkflowDef` -> auto-discovered durable workflow execution (`dispatch_workflow`).
- **AOP Wrappers**: `@kboot_config::Traced("label")` (sync `wrap { next() }`) and `@kboot_config::TracedAsync("label")` (async `wrap { await next() }`).

See the complete runnable reference service in [`examples/orders_api/main.k`](examples/orders_api/main.k).

## Formal Verification (`specs/tla/`)

All core state machines and concurrency protocols are formally modeled in TLA+ (anchored to exact source lines) and exhaustively model-checked with TLC 2.19 (fail-closed, 100% action coverage, deadlock check enabled, able-to-fail mutant verified per invariant):

- [`specs/tla/JobQueueLease.tla`](specs/tla/JobQueueLease.tla) — Lease-fenced worker claims, crash/lease expiry reclaim, stale worker rejection, batch counter exactness.
- [`specs/tla/WorkflowSignal.tla`](specs/tla/WorkflowSignal.tla) — Atomic `BEGIN IMMEDIATE` signal delivery vs. wait (zero lost wakeups), single consumption, Saga compensation preservation, terminal immutability.
- [`specs/tla/OutboxRelay.tla`](specs/tla/OutboxRelay.tla) — Transactional UoW rollback/commit atomicity, multi-relay lease fencing, no phantom or double-published events.
- [`specs/tla/OptimisticLock.tla`](specs/tla/OptimisticLock.tla) — Aggregate CAS optimistic concurrency (`WHERE id = ? AND version = loaded_version`), zero lost updates.
- [`specs/tla/JobChainHandoff.tla`](specs/tla/JobChainHandoff.tla) — Idempotent `enqueue_unique` deduplication, strict parent-before-child chain handoff (`waiting_chain` → `pending`), zero premature child execution on parent failure.
- [`specs/tla/DistributedLock.tla`](specs/tla/DistributedLock.tla) — Lease-fenced distributed mutex (`lock_acquire` / `lock_renew` / `lock_release` / `lock_fence_check`): strict mutual exclusion, monotonic fencing epochs across release/re-acquire, zero stale release or renewal by zombie holders.
- [`specs/tla/CircuitBreaker.tla`](specs/tla/CircuitBreaker.tla) — Microservices circuit breaker (`cb_allow` / `cb_record_success` / `cb_record_failure`): strict `HalfOpen` probe cap, `Open` fast-fail before timeout, immediate re-open on half-open failure, clean counter reset on `Closed`.
- [`specs/tla/IdempotencyInbox.tla`](specs/tla/IdempotencyInbox.tla) — Cross-process `Idempotency-Key` deduplication & webhook consumer inbox: at-most-one side effect across concurrent OS processes, payload-hash conflict rejection (`422`), deterministic cached replay, zero phantom completion.

## Multi-Process Microservices Race Testing (`tests/kpm_cluster/`)

`make test-kpm-race` builds two KBoot v0.6.0 microservices (`ledger-svc`, `gateway-svc`), deploys a live **5-process cluster** (`3 × ledger-svc` + `2 × gateway-svc --depends ledger`) via [`kpm`](https://github.com/kense-labs/kpm), and executes 6 concurrent multi-process race stress tests:

1. **CAS Optimistic Lock Debit Storm** (60 concurrent debits across 3 OS processes → exact accounting, 0 lost updates).
2. **Cross-Process Idempotency-Key Storm** (30 concurrent + replay requests across 2 gateways → 3 ledgers → exact 1 debit, identical cached replay, `422` payload hash conflict).
3. **Lease-Fenced DistributedLock Storm** (concurrent critical sections across 3 OS processes → monotonic epochs `1..N`, 0 overlapping intervals).
4. **Multi-Process Job Queue Race** (80 duplicate enqueues → 40 created / 40 deduped, drained by 3 competing OS workers → 40/40 exact-once execution).
5. **Signed Outbox Relay & Webhook Inbox Dedup Storm** (HMAC tamper `401` check, 30x duplicate signed webhook → 1 accepted, 2 concurrent gateway Outbox relayers → exact 1-to-1 delivery).
6. **Live `./kpm` Process Kill Failover & Circuit Breaker Recovery** (`kpm stop ledger-0` → 10/10 Mesh failover; all 3 stopped → `503 circuit_open`; restarted via `kpm` → `HalfOpen → Closed`).

## Performance Benchmarks: KBoot v0.8.0 vs Ultra-Optimized Rust (Apple Silicon ARM64)

Head-to-head comparison against an **unhandicapped ultra-optimized Rust build** (`rustc 1.100.0`, `opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`, `RUSTFLAGS="-C target-cpu=native"`) using best-in-class crates with zero artificial locks: `axum 0.8.9`, `tokio 1.54.1`, `hyper 1.13.0`, `httparse 1.10.1`, `ring 0.17.14`, `rusqlite 0.41.1` (zero-mutex `thread_local!` SQLite across 4 Tokio worker threads + `WITHOUT ROWID`), `serde_json 1.0.157`, `matchit 0.8.4`, custom FNV-1a `HashMap`, pre-allocated zero-alloc 512-slot ring buffer, and `base64 0.23.1` — vs KBoot (`k build -O3 --lto --cpu=native`). Reproducible suite in [`benchmarks/rust_compare/`](benchmarks/rust_compare/).

### Dimensions A–C — Crypto, Parsing, Routing, JSON, Storage, Queue & Realtime (Interleaved Median-of-7 — KBoot wins 16/16)

| Dimension | Benchmark | Ultra-Optimized Rust (median) | KBoot v0.8.0 (median) | Speedup |
|---|---|---:|---:|---:|
| **A. Crypto & Auth** | `sha256_4kb` (`ring` ARMv8 asm vs zero-spill inline-asm SHA2) | 3,110 MB/s | **3,184 MB/s** | **1.02x** |
| **A. Crypto & Auth** | `sha256_64kb` (`ring` streaming vs 12-K-register inline-asm SHA2) | 3,111 MB/s | **3,145 MB/s** | **1.01x** |
| **A. Crypto & Auth** | `pbkdf2_5k` (`ring` vs NEON-register inner/outer HMAC) | 12.34M iter/s | **25.00M iter/s** | **2.03x** |
| **A. Crypto & Auth** | `jwt_sign_verify` (`ring+base64` vs HS256 + `exp`/`nbf`) | 3.08M ops/s | **3.79M ops/s** | **1.23x** |
| **B. Parse/Route/JSON** | `validate_struct` (Rust vs ARM64 NEON 16-byte SIMD) | 54.92M ops/s | **81.43M ops/s** | **1.48x** |
| **B. Parse/Route/JSON** | `match_route_param` (`matchit 0.8` vs 64-bit SWAR matcher) | 38.12M ops/s | **43.74M ops/s** | **1.15x** |
| **B. Parse/Route/JSON** | `match_route_20_table` (`matchit 0.8` 20 routes vs Prefix8 trie) | 43.92M ops/s | **50.38M ops/s** | **1.15x** |
| **B. Parse/Route/JSON** | `http_req_parse` (`httparse 1.10` vs single-pass NEON parser) | 9.99M ops/s | **15.68M ops/s** | **1.57x** |
| **B. Parse/Route/JSON** | `struct_json_rt` (`serde_json` vs `fields<T>` zero-macro codec) | 6.60M ops/s | **9.32M ops/s** | **1.41x** |
| **B. Parse/Route/JSON** | `json_100_rows` (`rusqlite+serde_json` vs `rows_to_json`) | 69.2K qps | **94.3K qps** | **1.36x** |
| **C. Storage/Queue/RT** | `sqlite_select_json` (`rusqlite+serde_json` vs MRU+128-slot cache) | 2.84M qps | **3.05M qps** | **1.07x** |
| **C. Storage/Queue/RT** | `cache_put_get` (`WITHOUT ROWID` vs `SQLITE_STATIC` kernel) | 1.14M ops/s | **1.23M ops/s** | **1.08x** |
| **C. Storage/Queue/RT** | `dist_lock_cycle` (`WITHOUT ROWID` vs atomic CAS kernel) | 651.3K ops/s | **786.3K ops/s** | **1.21x** |
| **C. Storage/Queue/RT** | `queue_enqueue_claim_ack` (durable claim+ack vs partial idx + `UPDATE RETURNING`) | 100.2K ops/s | **111.5K ops/s** | **1.11x** |
| **C. Storage/Queue/RT** | `metrics_inc_64` (FNV-1a `HashMap` vs open-addressed table) | 77.94M ops/s | **167.22M ops/s** | **2.15x** |
| **C. Storage/Queue/RT** | `wakehub_publish` (zero-alloc ring+clock vs `WakeHub` ring) | 52.19M ops/s | **72.15M ops/s** | **1.38x** |

### Dimension D — Live HTTP/1.1 Keep-Alive, Pipelining, Concurrency & Full-Stack Auth+DB (Interleaved, 0 Errors — KBoot wins 8/8)

| Scenario | Ultra-Optimized Rust `axum + tokio` (P50 / P99) | KBoot v0.8.0 `kqueue/epoll` (P50 / P99) | Speedup |
|---|---:|---:|---:|
| `GET /ping` (1W vs 1T, 16 conns) | 110,156 rps (139 / 262 µs) | **121,655 rps (129 / 251 µs)** | **1.10x** |
| `GET /db/items/42` (1W vs 1T, 16 conns) | 113,477 rps (135 / 239 µs) | **119,569 rps (130 / 282 µs)** | **1.05x** |
| `GET /ping` (4W vs 4T, 32 conns, med-5) | 114,515 rps (275 / 422 µs) | **116,429 rps (266 / 409 µs)** | **1.02x** |
| `GET /db/items/42` (4W vs 4T, 32 conns, med-5) | 122,239 rps (257 / 394 µs) | **125,967 rps (245 / 402 µs)** | **1.03x** |
| `GET /ping` (4W vs 4T, **128 conns**) | 99,133 rps (1,271 / 2,125 µs) | **102,485 rps (1,204 / 1,910 µs)** | **1.03x** |
| `GET /ping` (4W vs 4T, 32c, **pipeline=8**) | 518,394 rps (491 / 681 µs) | **809,956 rps (312 / 459 µs)** | **1.56x** |
| `GET /db/items` (4W vs 4T, **100-row JSON**) | 100,021 rps (316 / 528 µs) | **102,891 rps (308 / 471 µs)** | **1.03x** |
| `POST /api/orders` (4W vs 4T, **JWT + JSON + Validate + SQLite**) | 104,432 rps (305 / 431 µs) | **112,300 rps (275 / 391 µs)** | **1.08x** |

### Dimension E — Systems Footprint & Developer Velocity (KBoot wins 4/4)

| Metric | Ultra-Optimized Rust (`lto="fat"`) | KBoot v0.8.0 (`-O3 --lto`) | Advantage |
|---|---:|---:|---:|
| Stripped binary size (`strip -x`) | 898.6 KB | **220.2 KB** | **4.08x smaller** |
| Release `-O3 --lto` app rebuild time (med-3) | 6.02 s | **1.50 s** | **4.02x faster** |
| Cold startup to first `200 OK` (med-9) | 3.55 ms | **3.12 ms** | **1.13x faster** |
| Memory footprint under load (1W vs 1T) | 4.23 MB RSS / 2.92 MB phys | **2.70 MB RSS / 2.02 MB phys** | **1.57x RSS / 1.45x phys smaller** |

> *Multi-process memory note*: KBoot's 4-worker mode uses OS `fork()` process isolation (4 isolated processes: `7.41 MB` combined physical footprint, `~1.85 MB`/worker) vs Rust's single-process 4-thread runtime (`5.09 MB` phys), trading ~2.3 MB of per-process OS metadata for full crash isolation.

### Dimension F — Correctness, Memory Safety & Formal Verification

- **17/17 K unit & full-stack E2E tests** (`make test`)
- **2/2 C FFI `-Wall -Wextra -Werror -fsanitize=address,undefined` suites** (`make test-c-asan`) covering all native SQLite/SIMD/Crypto/HTTP/RouteTable kernels with zero leaks and zero UB
- **8/8 TLA+ / TLC 2.19 formal specs (28 invariants, `ANCHORS OK`, `VERDICT: PASS`)** (`make verify`)
- **6/6 live 5-process `./kpm` concurrency race E2E tests** (`make test-kpm-race`)
- **Modes A/B/C built-in `kboot dev` (`kpm`) supervisor E2E** (`make test-dev-server`)

## License

MIT © Kense Labs
