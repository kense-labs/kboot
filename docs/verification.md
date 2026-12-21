# Formal Verification (TLA+) & Multi-Process Race Proofs

Concurrency bugs—lost updates, zombie lock holders, duplicate webhook deliveries, and lost workflow signals—rarely surface in single-threaded unit tests. KBoot proves concurrency safety at two complementary layers: **exhaustive TLA+ / TLC 2.19 model checking** and **live 5-process OS race storms**.

![9-Spec TLA+ Formal Verification Matrix](diagrams/svg/tla-verification-matrix.svg)

## 1. TLA+ / TLC 2.19 Model Checking (`specs/tla/` — 34 Specs)

Every specification in `specs/tla/` is anchored to exact lines of K source (`anchors.sh`), exhaustively checked by TLC 2.19 (with deadlock detection enabled and 100% action coverage), and validated against planted mutants so every invariant is proved capable of catching real bugs.

| Spec | Owning Package | Protocol Verified | Key Safety Invariants |
|---|---|---|---|
| [`JobQueueLease.tla`](../specs/tla/JobQueueLease.tla) | `kboot-queue` | Worker lease claims & crash recovery | Monotonic `lease_epoch` fencing, stale worker ACK/fail rejection (`409`), exact batch completion counters |
| [`JobChainHandoff.tla`](../specs/tla/JobChainHandoff.tla) | `kboot-queue` | Idempotent enqueue & parent→child job chains | `enqueue_unique` dedup, strict parent-before-child `waiting_chain → pending` handoff, zero premature child run on failure |
| [`WorkflowSignal.tla`](../specs/tla/WorkflowSignal.tla) | `kboot-workflow` | Durable workflow signals & Sagas | Atomic `BEGIN IMMEDIATE` wait/deliver (zero lost wakeups), single consumption, Saga compensation preservation, terminal immutability |
| [`OutboxRelay.tla`](../specs/tla/OutboxRelay.tla) | `kboot-orm` | Transactional UoW Outbox relay | Commit/rollback atomicity, multi-relay lease fencing, zero phantom or double-published events |
| [`OptimisticLock.tla`](../specs/tla/OptimisticLock.tla) | `kboot-orm` | Aggregate CAS concurrency | `WHERE id = ? AND version = loaded_version` guarantees zero lost updates |
| [`DistributedLock.tla`](../specs/tla/DistributedLock.tla) | `kboot-orm` | Lease-fenced distributed mutex | Strict mutual exclusion, strictly monotonic fencing epochs across release/re-acquire, zombie holder rejection |
| [`CircuitBreaker.tla`](../specs/tla/CircuitBreaker.tla) | `kboot-mesh` | Microservices circuit breaker | Strict `HalfOpen` probe concurrency cap, `Open` fast-fail before cooldown, immediate re-open on probe failure, clean `Closed` reset |
| [`IdempotencyInbox.tla`](../specs/tla/IdempotencyInbox.tla) | `kboot-mesh` | Cross-process Idempotency & Webhook Inbox | At-most-one side effect across OS processes, payload-hash conflict `422`, deterministic cached replay, zero phantom completion |
| [`WsHubLifecycle.tla`](../specs/tla/WsHubLifecycle.tla) | `kboot-realtime` | WebSocket room hub lifecycle | Connection generation (`conn_gen`) fencing across socket reuse and race-free room cleanup |
| [`TenantPoolIsolation.tla`](../specs/tla/TenantPoolIsolation.tla) | `kboot-orm` | Multi-tenant DB pool RLS session reset & fencing | Zero cross-tenant leak, zero double checkout, dirty reset eviction to `empty`, stale `lease_gen` release rejection |
| [`StreamConsumerOffset.tla`](../specs/tla/StreamConsumerOffset.tla) | `kboot-mesh` | Atomic KMQ stream consumer offset ledger | At-most-once business effect, offset never exceeds applied effect, payload-hash conflict halts consumer group |
| [`WorkflowBudgetCancel.tla`](../specs/tla/WorkflowBudgetCancel.tla) | `kboot-workflow` | AI/Agent workflow budget guard & cooperative cancel | `spentUnits <= MaxBudget`, crash replay never double-charges, zero charges after cancel or policy revocation |
| [`TlsCertRotation.tla`](../specs/tla/TlsCertRotation.tla) | `kboot-http` | Pure-K TLS 1.3 double-buffered cert hot-rotation | Active slot always valid & key-matched, reader snapshots never torn, invalid rotations preserve active slot, monotonic generation |
| [`LayeredCacheInvalidation.tla`](../specs/tla/LayeredCacheInvalidation.tla) | `kboot-realtime` | L1+L2 layered cache & O(1) epoch invalidation | Zero stale/revoked reads after invalidation or remote epoch bump, `l1Epoch <= cacheEpoch`, revoked keys absent from L2 |
| [`NestedTxSavepoint.tla`](../specs/tla/NestedTxSavepoint.tla) | `kboot-orm` | Nested Savepoint transaction propagation & rollback-only | Outer rollback discards released inner savepoints, `rollbackOnly` blocks outer commit, depth matches active state |
| [`MigrationLedger.tla`](../specs/tla/MigrationLedger.tla) | `kboot-orm` | SHA-256 drift-verified migration ledger | Ledger strictly matches schema DDL, every applied version has checksum, failed DDL leaves zero partial state, no double apply |
| [`UpgradeRollback.tla`](../specs/tla/UpgradeRollback.tla) | `kboot-orm` | Distributed migration lease lock & Expand/Verify/Contract upgrade rollback | Single lock holder mutex, monotonic lock epoch, rolling reader compatibility, contract requires verified, safe rollback |
| [`ServiceCredentialRotation.tla`](../specs/tla/ServiceCredentialRotation.tla) | `kboot-auth` | KVault `OPS-01` zero-restart dual-key credential rotation | Active key always valid, expired previous key rejected, zero historical key reuse, grace window never truncated |
| [`QuotaReservation.tla`](../specs/tla/QuotaReservation.tla) | `kboot-orm` | `INF-02` two-phase quota reservation, settle & crash-reclaim release | `used + reserved <= Limit` zero oversell, `reserved` equals sum of active holds, non-negative balances, at-most-once settlement |
| [`AsyncTaskCancelDispose.tla`](../specs/tla/AsyncTaskCancelDispose.tla) | `kboot-http` | Async task mid-`await` cancellation & nested `using`/`dispose()` unwind | Zero resource leaks on terminal states, idempotent at-most-once disposal, cancellation always rolls back uncommitted inner tx, strict LIFO (inner tx before outer socket) unwind |
| [`AsyncFanoutTimeout.tla`](../specs/tla/AsyncFanoutTimeout.tla) | `kboot-mesh` | Concurrent async fan-out (`tasks::join2`/`tasks::timeout`) & cancel-safe CircuitBreaker | `HalfOpen` probes strictly bounded by `MaxProbes`, timeout cancellation drains `halfOpenInFlight` back to 0 (zero probe leak), sockets closed on idle/cancel, `defer` settles all cancelled children |
| [`AsyncJobLeaseCancel.tla`](../specs/tla/AsyncJobLeaseCancel.tla) | `kboot-queue` | `@Job` async worker lease & `JobLeaseGuard` cancel unwind | Lease-epoch fencing guarantees at-most-once completion, mid-await cancellation releases lease via `dispose()` (never stranded `running`), idle/done workers hold no active guard, idempotent disposal |
| [`AsyncServerShutdownDrain.tla`](../specs/tla/AsyncServerShutdownDrain.tla) | `kboot-http` | `AsyncServerHandle` graceful shutdown drain & `AsyncPeerLease` | Zero accepts after drain begins, listener closes only when `activeConns == 0`, `activeConns` matches live peer leases, CAS-idempotent listener disposal |
| [`JwksKeyRotation.tla`](../specs/tla/JwksKeyRotation.tla) | `kboot-auth` | Multi-alg (`ES256` + `EdDSA`) OIDC JWKS rotation, sticky revocation & TTL cache | Revoked `kid` tombstones can never be resurrected by stale JWKS snapshots, zero stale-TTL or algorithm-confusion token accepts, monotonic `fetchedAt` |
| [`PgAsyncPool.tla`](../specs/tla/PgAsyncPool.tla) | `kboot-orm` | Cancel-safe, generation-fenced Async PostgreSQL connection pool (`PgAsyncPool`) | Zero double-checkout across concurrent workers, strict bounded slot capacity, `defer` rollback on connect cancel/fail, stale `lease_gen` release rejection, zero idle sockets after close |
| [`AsyncBulkheadIsolation.tla`](../specs/tla/AsyncBulkheadIsolation.tla) | `kboot-mesh` | Cancel-safe async `Bulkhead` concurrency isolation & `BulkheadPermit` | `inFlight <= MaxConcurrent`, exact permit & waiter conservation under mid-wait timeout/cancel, backing store freed at most once and never while in use |
| [`AsyncKeepAliveDrain.tla`](../specs/tla/AsyncKeepAliveDrain.tla) | `kboot-http` | Async-First HTTP/1.1 Keep-Alive connection reuse & graceful drain | Exact `activeConns` conservation, zero `Connection: keep-alive` sent after drain begins, bounded requests per persistent connection, clean drain termination to 0 peers |
| [`PgTlsHandshake.tla`](../specs/tla/PgTlsHandshake.tla) | `kboot-orm` | PostgreSQL `SSLRequest` + Pure-K RFC 8446 TLS 1.3 negotiation | Zero cleartext downgrade under `PG_SSL_REQUIRE`, TLS active only after server `'S'` + handshake success, zero socket leaks on failure/cancel, zero credentials sent on failed handshake |
| [`GracefulLifecycle.tla`](../specs/tla/GracefulLifecycle.tla) | `kboot-config` / `kboot` | Declarative `@OnStart` / `@OnShutdown` startup/shutdown lifecycle & listener drain | Listener opens strictly after `@OnStart` succeeds (`ListenRequiresStartupOk`), `@OnShutdown` runs strictly after `activeConns == 0` (`ShutdownHooksAfterDrain`), zero accepts during shutdown |
| [`PgAsyncTxGuard.tla`](../specs/tla/PgAsyncTxGuard.tla) | `kboot-orm` | Cancel-safe async PostgreSQL transaction guard (`PgAsyncTxGuard`) & dirty socket eviction | At-most-once commit/rollback (`NoDoubleFinalize`), zero commit after rollback/cancel, idle pool connections never hold open tx or dirty socket (`CleanConnectionOnRelease`, `EvictOnDirtyRollback`) |
| [`TotpReplayGuard.tla`](../specs/tla/TotpReplayGuard.tla) | `kboot-auth` | RFC 6238 TOTP MFA step-window replay fencing & single-use recovery codes | Zero same-window or skew-window code replay (`NoCodeReplay`), strictly monotonic `lastUsedStep` (`MonotonicLastStep`), each recovery code redeemed at most once (`RecoveryCodeSingleUse`) |
| [`TokenBucketLimiter.tla`](../specs/tla/TokenBucketLimiter.tla) | `kboot-mesh` | Cancel-safe atomic `TokenBucket` rate limiter | `0 <= tokens <= Capacity` (`TokensBounded`), monotonic refill clock (`MonotonicClock`), strict token conservation `totalConsumed + tokens == Capacity + totalRefilled` (`StrictConservation`) |
| [`AsyncWorkerPoolDrain.tla`](../specs/tla/AsyncWorkerPoolDrain.tla) | `kboot-queue` | Bounded concurrent `@Job` worker pool (`run_worker_pool` / `run_worker_pool_async`) & graceful drain | `inFlight <= MaxWorkers` (`BoundedConcurrency`), zero claims after stop (`NoClaimAfterStop`), exit strictly at `inFlight == 0` (`DrainBeforeExit`), exact completion conservation (`completed + failed + inFlight == claimed`) |
| [`DiGraphResolution.tla`](../specs/tla/DiGraphResolution.tla) | `kboot-config` | Compile-time `@Injectable` / `@Inject` / `@Provide` / `@Override` DI graph resolution | Zero cyclic dependency accepted (`NoCycleAccepted`), bounded DFS stack (`StackBounded`), `@Override` mocks strictly preempt production providers (`OverrideTakesPrecedence`), clean stack unwind (`StackCleanOnDone`) |

Run all 34 specs (standard or large state-space configs) or run the entire CI locally via KAct (`make ci-kact`):

```bash
make verify
make verify-large
```

## 2. Live 5-Process `./kpm` Concurrency Race Suite (`tests/kpm_cluster/`)

![5-Process Microservices Mesh](diagrams/svg/mesh-kpm-cluster.svg)

`make test-kpm-race` compiles [`ledger_svc.k`](../tests/kpm_cluster/ledger_svc.k) and [`gateway_svc.k`](../tests/kpm_cluster/gateway_svc.k), boots a real **5-process cluster (`3 × ledger-svc` + `2 × gateway-svc`)** under `kpm`, and validates 6 concurrent storms:

1. **CAS Optimistic Lock Debit Storm** — 60 concurrent debits across 3 OS processes → exact balance, `0` lost updates.
2. **Cross-Process Idempotency-Key Storm** — 30 concurrent + replay requests across 2 gateways → 3 ledgers → exact `1` debit, identical cached replay, `422` on payload hash conflict.
3. **Lease-Fenced DistributedLock Storm** — concurrent critical sections across 3 OS processes → strictly monotonic epochs `1..N`, `0` overlapping intervals.
4. **Multi-Process Job Queue Race** — 80 duplicate enqueues → 40 created / 40 deduped, drained by 3 competing workers → 40/40 exact-once execution.
5. **Signed Outbox Relay & Webhook Inbox Storm** — HMAC tamper `401` rejection, 30× duplicate signed webhook → `1` accepted, 2 competing Outbox relayers → exact 1-to-1 delivery.
6. **Live Process Kill Failover & Circuit Breaker Recovery** — `kpm stop ledger-0` → 10/10 Mesh failover; all 3 stopped → `503 circuit_open`; restarted → `HalfOpen` (1 probe) → `Closed`.

```bash
# Run sequentially (both bind local test ports 19100..19290):
make test-kpm-race && make test-dev-server
```
