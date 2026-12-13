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

## Performance Benchmarks: KBoot v0.7.0 vs Optimal Rust (Apple M6, 12-Core ARM64)

Head-to-head comparison against an optimal Rust build (`rustc 1.100.0`, `opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`, `RUSTFLAGS="-C target-cpu=native"`) using top Rust crates (`axum 0.8.9`, `tokio 1.54.1`, `ring 0.17.14`, `rusqlite 0.41.1`, `serde_json 1.0.157`, `matchit 0.8.4`, `base64 0.23.1`) vs KBoot (`k build -O3 --lto --cpu=native`). Reproducible suite in [`benchmarks/rust_compare/`](benchmarks/rust_compare/).

### Microbenchmarks (Interleaved Median-of-9, Warm P-Core — KBoot wins 11/11)

| Benchmark | Optimal Rust (median) | KBoot v0.7.0 (median) | Speedup |
|---|---:|---:|---:|
| `sha256_4kb` (`ring` ARMv8 asm vs pipelined ARMv8 SHA2) | 3,400 MB/s | **3,435 MB/s** | **1.01x** |
| `pbkdf2_5k` (`ring` vs NEON-register inner/outer HMAC) | 13.71M iter/s | **25.51M iter/s** | **1.86x** |
| `jwt_sign_verify` (`ring+base64` vs HS256 + `exp`/`nbf`) | 3.60M ops/s | **4.36M ops/s** | **1.21x** |
| `validate_struct` (Rust vs ARM64 NEON 16-byte SIMD) | 82.59M ops/s | **109.89M ops/s** | **1.33x** |
| `match_route_param` (`matchit 0.8` vs 64-bit SWAR matcher) | 42.30M ops/s | **53.28M ops/s** | **1.26x** |
| `sqlite_select_json` (`rusqlite+serde_json` vs 128-slot cache) | 3.33M qps | **3.75M qps** | **1.13x** |
| `metrics_inc_64` (`HashMap` vs O(1) open-addressed table) | 109.11M ops/s | **205.76M ops/s** | **1.89x** |
| `wakehub_publish` (`VecDeque` vs in-place power-of-2 ring) | 48.80M ops/s | **77.40M ops/s** | **1.59x** |
| `struct_json_rt` (`serde_json` vs `fields<T>` zero-macro codec) | 8.08M ops/s | **12.33M ops/s** | **1.53x** |
| `cache_put_get` (`rusqlite` vs `WITHOUT ROWID` C kernel) | 1.36M ops/s | **1.60M ops/s** | **1.18x** |
| `dist_lock_cycle` (`rusqlite` vs `WITHOUT ROWID` CAS lock) | 635.0K ops/s | **909.9K ops/s** | **1.43x** |

### Live HTTP/1.1 Keep-Alive Throughput & Latency (Median-of-3, 0 Errors — KBoot wins 4/4)

| Scenario | Optimal Rust `axum + tokio` (P50 / P99) | KBoot v0.7.0 `kqueue/epoll` (P50 / P99) | Speedup |
|---|---:|---:|---:|
| `GET /ping` (1 worker, 16 conns) | 138,469 rps (111 / 194 µs) | **149,088 rps (106 / 179 µs)** | **1.08x** |
| `GET /db/items/7` (1 worker, 16 conns) | 138,070 rps (115 / 192 µs) | **144,758 rps (109 / 196 µs)** | **1.05x** |
| `GET /ping` (4 workers, 32 conns) | 131,586 rps (238 / 362 µs) | **136,276 rps (224 / 384 µs)** | **1.04x** |
| `GET /db/items/7` (4 workers, 32 conns) | 126,414 rps (244 / 424 µs) | **129,665 rps (242 / 350 µs)** | **1.03x** |

## License

MIT © Kense Labs
