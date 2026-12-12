# KBoot — Full-Stack DDD Web Framework for K

**KBoot** is the K-language monorepo web framework inspired by [Laravel for Rust](https://laravel.com/rust), deeply architected around **Domain-Driven Design (DDD)**.

Built on K's compile-time `@Decorator` reflection, `const for` specialization, memory-safe data stacks, native SQLite3 C FFI, and zero-overhead TCP networking.

## Monorepo Architecture (12 Sub-Packages)

| Sub-Package | Module | Laravel-for-Rust Equivalent & DDD Role |
|---|---|---|
| `packages/kboot-ddd` | `kboot_ddd` | Deep DDD Kernel: `@BoundedContext`, `@Aggregate`, `@Entity`, `@ValueObject`, `@CommandHandler`, `@QueryHandler`, `@EventListener`, `@Policy`, `AggregateMeta` (optimistic locking), `EventCollector`, `UnitOfWork`, `Specification`, `DomainError` |
| `packages/kboot-config` | `kboot_config` | `.env` parser, layered `Config`, structured JSON `Logger` with automatic secret redaction, Prometheus `Metrics` |
| `packages/kboot-auth` | `kboot_auth` | Pure-K SHA-256, HMAC-SHA256, PBKDF2-SHA256, Base64URL, HS256 JWT, OAuth 2.1 PKCE, pairing codes, unified resource Access Policy Gate |
| `packages/kboot-validation` | `kboot_validation` | `#[laravel::input]` equivalent: compile-time `@Required`, `@MinLen`, `@MaxLen`, `@Range`, `@Email`, `@Slug`, `@OneOf`, `@PublicUrl` (SSRF guard), `@Sensitive` (auto-redacted logs), tri-state `Patch<T>`, RFC 422 error bags |
| `packages/kboot-http` | `kboot_http` | Native TCP HTTP/1.1 Server & Client, `@Get`/`@Post`/`@Put`/`@Patch`/`@Delete` compile-time route discovery, `:param`/`{param}`/`*wildcard` matching, CORS, SSE streaming writer |
| `packages/kboot-orm` | `kboot_orm` | Eloquent-inspired Typed ORM: `@Table`/`@Column`/`@PrimaryKey` DDL generation, native SQLite3 WAL C FFI driver + pure-K PostgreSQL v3 wire driver, fluent `QueryBuilder`, versioned migrations, DDD Transactional Outbox |
| `packages/kboot-realtime` | `kboot_realtime` | Pure-K Redis RESP2 client, in-process + Redis `WakeHub` SSE pub/sub fan-out, RFC 6455 WebSocket handshake (SHA-1) & framing |
| `packages/kboot-queue` | `kboot_queue` | `@Job` & `@Scheduled` decorators, DB-backed durable job queue with atomic claim, exponential retry backoff, dead-letter queue, job batches, 5-field Cron scheduler |
| `packages/kboot-workflow` | `kboot_workflow` | Durable multi-step Workflows surviving restarts/deploys: memoized step checkpoints (`wf_step`), Signal/Approval suspension (`wf_wait_signal`/`wf_deliver_signal`), Saga compensation |
| `packages/kboot-inertia` | `kboot_inertia` | First-class Inertia.js server protocol (`X-Inertia`, `409 Conflict` version reload, partial reloads, HTML SPA shell) |
| `packages/kboot-cli` | `kboot_cli` | Artisan-style scaffolding & DDD code generators (`new`, `make:aggregate`, `make:controller`, `make:migration`, `doctor`) |
| `packages/kboot` | `kboot` | Umbrella framework crate composing all 11 sub-packages via `kboot::configure()` + `serve_forever()` |

## Quick Start

```bash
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
