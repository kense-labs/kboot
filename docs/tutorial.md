# KBoot Progressive Full-Stack Textbook (9 Chapters)

> A hands-on engineering textbook taking you from zero-reflection compile-time fundamentals to a 5-process fault-tolerant microservices cluster proven with 9 TLA+ specifications.

<!-- KB_SCROLLY_TUTORIAL -->

## Course Syllabus

### Part I: Mental Model, Web Security & DDD Modeling

| Chapter | Core Topics | Modules | Companion Projects |
| :--- | :--- | :--- | :--- |
| [Chapter 1: Mental Model & 5 Namespaces](tutorial/ch01-mental-model.html) | Compile-time `const for`, `kboot.prelude`, `root struct` & trailing-block rules | `kboot` | `orders_api` |
| [Chapter 2: HTTP Routing, JWT Rotation & Validation](tutorial/ch02-http-validation.html) | Prefix8 routing, `JwtKeyRing`, RBAC/ACL, 128B LUT validation, `Patch<T>`, `@PublicUrl` | `kboot-http` · `kboot-auth` · `kboot-validation` | `orders_api` · `saas_console` |
| [Chapter 3: DDD Aggregates, Value Objects & UoW](tutorial/ch03-ddd-modeling.html) | `EntityId` / `Money`, `DomainError` mapping, `SpecResult`, `AggregateMeta`, `UnitOfWork` | `kboot-ddd` | `orders_api` · `taskboard_realtime` |

### Part II: Persistence, Production Telemetry & Realtime Full-Stack

| Chapter | Core Topics | Modules | Companion Projects |
| :--- | :--- | :--- | :--- |
| [Chapter 4: ORM Engine, Migrations, CAS & Outbox](tutorial/ch04-orm-transactions.html) | SQLite WAL 64-slot LRU / PG v3, `QueryBuilder`, `db_cas_version`, Outbox, `DistributedLock` | `kboot-orm` | `orders_api` · `saas_console` |
| [Chapter 5: Config Audits, Redacted Logs & Prometheus](tutorial/ch05-config-observability.html) | Fail-fast `ConfigReport`, 8-pattern `redact_secrets`, `@Traced`, `Metrics` + `LatencyHistogram` | `kboot-config` | `saas_console` |
| [Chapter 6: Realtime WebSockets & Inertia.js v2](tutorial/ch06-realtime-inertia.html) | RFC 6455 Origin guard, `WsHub` gen fencing, `PresenceRegistry`, `WakeHub` SSE, Inertia partial reloads | `kboot-realtime` · `kboot-inertia` | `taskboard_realtime` · `saas_console` |

### Part III: Durable Async Orchestration & Service Mesh

| Chapter | Core Topics | Modules | Companion Projects |
| :--- | :--- | :--- | :--- |
| [Chapter 7: Durable Queues, Chains & Cron](tutorial/ch07-queues-cron.html) | `@Job`, `enqueue_unique`, `lease_epoch` fencing, `enqueue_chain_next`, DLQ replay, `@Scheduled` | `kboot-queue` | `orders_api` · `payout_saga` |
| [Chapter 8: Memoized Workflows & Saga Compensation](tutorial/ch08-workflows-saga.html) | `@WorkflowDef`, memoized `wf_step`, zero-lost-wakeup signals, `wf_sleep`, reverse Saga | `kboot-workflow` | `payout_saga` |
| [Chapter 9: Service Mesh, Breakers & 5-Process Cluster](tutorial/ch09-mesh-cluster.html) | Discovery, `CircuitBreaker`, fenced `Idempotency-Key`, webhook inbox, `kboot.dev.kcl` | `kboot-mesh` · `kboot-cli` | `kpm_cluster` |

## Run All Companion Suites

```bash
make pure-k-check && make test && make test-examples
```

Start directly with **[Chapter 1: Mental Model, Zero Reflection & 5 Namespaces](tutorial/ch01-mental-model.html)**.
