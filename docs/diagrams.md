# KBoot Architecture Diagrams

All 7 vector diagrams below are generated directly from `docs/diagrams/generate_diagrams.py` in crisp SVG and automatically switch between light and native dark themes. Click any diagram (or **Inspect**) to zoom full-screen.

## 1. 13-Package Acyclic Layered Architecture

Shows the strict upward dependency DAG from zero-dependency `kboot-ddd` and `kboot-config` through persistence, HTTP, realtime, durable execution, and microservices mesh into the `kboot` umbrella crate.

[![13-Package Acyclic Architecture](diagrams/svg/kboot-layered-architecture.svg)](diagrams/svg/kboot-layered-architecture.svg)

## 2. Compile-Time Convention Namespaces

Shows how a single `import kboot.prelude;` unlocks bare decorators across `kboot_models`, `kboot_routes`, `kboot_listeners`, `kboot_jobs`, and `kboot_workflows`, statically expanded via `const for` into a zero-reflection native binary.

[![Compile-Time Convention Namespaces](diagrams/svg/compile-time-namespaces.svg)](diagrams/svg/compile-time-namespaces.svg)

## 3. Pure-K HTTP/1.1 Keep-Alive Reactor Pipeline

Traces a request from the 512-peer TCP reactor through single-pass HTTP/1.1 parsing, Prefix8 route dispatch, 128-byte LUT validation, 64-slot LRU SQLite execution, response serialization, and built-in maintenance ticks.

[![Pure-K HTTP/1.1 Keep-Alive Reactor Pipeline](diagrams/svg/request-reactor-pipeline.svg)](diagrams/svg/request-reactor-pipeline.svg)

## 4. DDD Optimistic Locking, UnitOfWork & Transactional Outbox

Illustrates how `db_cas_version` (`WHERE version = loaded_version`) and `flush_uow_outbox` commit inside one ACID transaction, feeding both post-commit `@EventListener` fan-out and lease-fenced HMAC-signed webhook relays.

[![DDD CAS & Transactional Outbox](diagrams/svg/ddd-uow-outbox.svg)](diagrams/svg/ddd-uow-outbox.svg)

## 5. Lease-Fenced Job Queue & Durable Workflow / Saga Engine

Compares the state machines of `kboot-queue` (monotonic `lease_epoch`, parent→child chains, batches, DLQ, Cron) and `kboot-workflow` (`wf_step` memoization, atomic `BEGIN IMMEDIATE` signals, durable sleep, Saga compensation).

[![Queue & Workflow Saga Engine](diagrams/svg/queue-workflow-saga.svg)](diagrams/svg/queue-workflow-saga.svg)

## 6. 5-Process `kpm` Microservices Mesh & `kboot dev` Cluster

Maps the live 5-process cluster (`3 × ledger-svc` + `2 × gateway-svc`) orchestrated by `kboot.dev.kcl`, showing `ServiceRegistry` heartbeats, Round-Robin failover, `CircuitBreaker` recovery, and the 6 race storms.

[![5-Process Microservices Mesh](diagrams/svg/mesh-kpm-cluster.svg)](diagrams/svg/mesh-kpm-cluster.svg)

## 7. 9-Spec TLA+ / TLC 2.19 Formal Verification Matrix

Summarizes every formally verified protocol in `specs/tla/` alongside its owning package, key safety invariants, source-line anchoring, and fail-closed mutant verification pipeline.

[![TLA+ Formal Verification Matrix](diagrams/svg/tla-verification-matrix.svg)](diagrams/svg/tla-verification-matrix.svg)
