# KBoot — Full-Stack DDD Web Framework for K

**KBoot** (`kense-labs/kboot`) is the K-language monorepo superproject inspired by [Laravel for Rust](https://laravel.com/rust), deeply architected around **Domain-Driven Design (DDD)**.

It composes **11 independent public sub-repositories** (`kense-labs/kboot-*`) mounted as Git submodules under `packages/`, alongside the umbrella `packages/kboot` crate, end-to-end tests, performance benchmarks, and TLA+/TLC formal verification proofs.

## Monorepo & Sub-Repositories Architecture (11 Submodules + Umbrella Crate)

| Sub-Repository / Submodule | Mount Path | Module | Laravel-for-Rust Equivalent & DDD Role |
|---|---|---|---|
| [kense-labs/kboot-ddd](https://github.com/kense-labs/kboot-ddd) | `packages/kboot-ddd` | `kboot_ddd` | Deep DDD Kernel: `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, `@CommandHandler`, `@QueryHandler`, `@Policy`, checked `Money`, `AggregateMeta` optimistic locking, `EventCollector`, `UnitOfWork`, `Specification` |
| [kense-labs/kboot-config](https://github.com/kense-labs/kboot-config) | `packages/kboot-config` | `kboot_config` | `.env` parser, layered `Config`, secret-redacting JSON `Logger`, O(1) hash-indexed Prometheus counters/gauges/summaries |
| [kense-labs/kboot-auth](https://github.com/kense-labs/kboot-auth) | `packages/kboot-auth` | `kboot_auth` | Pure-K SHA-256, precomputed-midstate HMAC/PBKDF2-SHA256, Base64URL, fast-path HS256 JWT, OAuth 2.1 PKCE, signed cookies, unified DDD Access Policy Gate |
| [kense-labs/kboot-validation](https://github.com/kense-labs/kboot-validation) | `packages/kboot-validation` | `kboot_validation` | `#[laravel::input]` equivalent: compile-time `@Required`, `@MinLen`, `@MaxLen`, `@Range`, `@Email`, `@Slug`, `@OneOf`, hardened SSRF `@PublicUrl`, `@Sensitive`, tri-state `Patch<T>`, RFC 422 bags |
| [kense-labs/kboot-http](https://github.com/kense-labs/kboot-http) | `packages/kboot-http` | `kboot_http` | Native TCP HTTP/1.1 Keep-Alive Server & Client, `@Get`/`@Post`/`@Put`/`@Patch`/`@Delete`, zero-alloc `:param`/`{param}`/`*wildcard` matching, coalesced writes, CORS, SSE, O(1) `RateLimiter` |
| [kense-labs/kboot-orm](https://github.com/kense-labs/kboot-orm) | `packages/kboot-orm` | `kboot_orm` | Eloquent-inspired Typed ORM: `@Table`/`@Column`/`@PrimaryKey` DDL, SQLite3 WAL C FFI with 64-slot LRU stmt cache & single-call JSON rows, pure-K PostgreSQL v3 wire driver, CAS locks, migrations, lease-fenced Outbox Relay |
| [kense-labs/kboot-realtime](https://github.com/kense-labs/kboot-realtime) | `packages/kboot-realtime` | `kboot_realtime` | Pure-K RFC 6455 WebSocket handshake (SHA-1) & framing, Redis RESP2 client, circular-ring `WakeHub` SSE fan-out |
| [kense-labs/kboot-queue](https://github.com/kense-labs/kboot-queue) | `packages/kboot-queue` | `kboot_queue` | `@Job` & `@Scheduled`, durable DB job queue with `lease_epoch` fencing, crash lease reclaim, exponential backoff, atomic job batches, DLQ replay, 5-field Cron scheduler |
| [kense-labs/kboot-workflow](https://github.com/kense-labs/kboot-workflow) | `packages/kboot-workflow` | `kboot_workflow` | Durable multi-step Workflows: memoized `wf_step`, atomic `BEGIN IMMEDIATE` signal wait/deliver, durable sleep timers, Saga compensation preservation, terminal immutability |
| [kense-labs/kboot-inertia](https://github.com/kense-labs/kboot-inertia) | `packages/kboot-inertia` | `kboot_inertia` | First-class Inertia.js v2 server protocol (`X-Inertia`, `409 Conflict`, `Partial-Data` & `Partial-Except`, validation errors, HTML SPA shell) |
| [kense-labs/kboot-cli](https://github.com/kense-labs/kboot-cli) | `packages/kboot-cli` | `kboot_cli` | Artisan-style CLI executable (`new`, `make:aggregate`, `make:controller`, `make:migration`, `make:job`, `make:workflow`, `doctor`, `version`) |
| **Umbrella Crate** (this repo) | `packages/kboot` | `kboot` | Composes all 11 submodules via `kboot::configure()`, 64-conn Keep-Alive reactor `serve_forever()`, `maintenance_tick()`, full-stack E2E tests & benchmarks |

## Quick Start

```bash
# Clone superproject with all 11 submodules
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot

# Lock, audit, run all 13 K test suites (incl. full-stack E2E), C FFI ASan/UBSan harness, and build CLI
make all

# Run native -O3 --lto --cpu=native microbenchmarks
make bench

# Run TLA+/TLC formal verification across all 4 concurrency & consistency specs
make verify

# Use the compiled Artisan-style CLI
./build/kboot doctor
./build/kboot make:aggregate billing Invoice
./build/kboot make:job billing charge_card
./build/kboot make:workflow payout_saga
```

## Formal Verification (`specs/tla/`)

All core state machines and concurrency protocols are formally modeled in TLA+ (anchored to exact source lines) and exhaustively model-checked with TLC 2.19 (fail-closed, 100% action coverage, deadlock check enabled, able-to-fail mutant verified per invariant):

- [`specs/tla/JobQueueLease.tla`](specs/tla/JobQueueLease.tla) — Lease-fenced worker claims, crash/lease expiry reclaim, stale worker rejection, batch counter exactness.
- [`specs/tla/WorkflowSignal.tla`](specs/tla/WorkflowSignal.tla) — Atomic `BEGIN IMMEDIATE` signal delivery vs. wait (zero lost wakeups), single consumption, Saga compensation preservation, terminal immutability.
- [`specs/tla/OutboxRelay.tla`](specs/tla/OutboxRelay.tla) — Transactional UoW rollback/commit atomicity, multi-relay lease fencing, no phantom or double-published events.
- [`specs/tla/OptimisticLock.tla`](specs/tla/OptimisticLock.tla) — Aggregate CAS optimistic concurrency (`WHERE id = ? AND version = loaded_version`), zero lost updates.

## License

MIT © Kense Labs
