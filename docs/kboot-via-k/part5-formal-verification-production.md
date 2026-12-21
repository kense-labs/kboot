# Part V · Formal Verification Forensics & Production Engineering

Parts I through IV examined KBoot's runtime, wire protocols, persistence engines, and distributed coordination primitives. Part V explains how KBoot proves those state machines stay correct as the codebase evolves: the fail-closed 5-gate TLC 2.19 pipeline, five real state-by-state counterexample forensics anchored directly to `specs/tla/*.tla` and production K lines, the live multi-process race/fuzz/soak test harnesses, zero-allocation W3C/OTLP observability, deterministic feature flags, and a production operations runbook.

---

## Chapter 16 · Fail-Closed TLA+ / TLC 2.19 Methodology & The 34-Spec Matrix

### 16.1 Preventing Spec Drift: The 5-Gate Fail-Closed Pipeline

Formal models lose value the day production code changes without updating the specification—or when someone silently relaxes a failing invariant to make CI green. KBoot's `make verify` and `make verify-large` targets enforce five non-negotiable gates before returning `PASS`:

1. **Source-Line Anchors (`anchors.sh`)**: Every state variable and action in `specs/tla/*.tla` carries a machine-checked source comment referencing the exact file, line span, and commit:
   ```tla
   \* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6
   \* anchor Put: kboot_realtime.k:1314-1325@ab5ffc6
   ```
   Before TLC launches, `anchors.sh` verifies every anchored file and symbol against the live repository. Moving or deleting production logic without re-anchoring fails CI immediately.
2. **Frozen Invariant Digests (`.frozen`)**: Each specification pairs with a `specs/tla/<Spec>.frozen` SHA-256 manifest hashing its `INVARIANT` block. Editing or weakening an invariant without explicit re-review fails the digest gate.
3. **Mandatory Deadlock Checking**: Every `.cfg` and `.large.cfg` runs TLC 2.19 with deadlock detection enabled (`-deadlock` is forbidden). A protocol that prevents data corruption only by wedging forever fails immediately.
4. **Zero-Unexplored Queue & 100% Action Coverage**: A `PASS` verdict requires non-zero distinct states, an empty unexplored queue, and **every declared TLA+ action firing at least once**—catching typos that accidentally make an adversarial timeout or crash branch unreachable.
5. **Planted Mutant Kills**: Every safety invariant is validated against a deliberate mutant (e.g. removing `AND lease_epoch = ?` or skipping `dirty_socket` eviction) to verify that TLC actually produces a counterexample when the guard is broken.

### 16.2 The Complete 34-Spec Verification Matrix

| Subsystem | TLA+ Specifications (34 Total) | Verified Safety Properties |
| :--- | :--- | :--- |
| **Runtime, Async & DI (6)** | `AsyncTaskCancelDispose`, `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `GracefulLifecycle`, `DiGraphResolution`, `AsyncWorkerPoolDrain` | Strict LIFO `using` unwind on cancel, zero dropped keep-alive/shutdown requests, reverse `@OnShutdown` order, DAG acyclicity + `@Override` precedence + clean stack, zero in-flight after worker drain |
| **Security & Crypto (4)** | `JwksKeyRotation`, `TlsCertRotation`, `ServiceCredentialRotation`, `TotpReplayGuard` | Sticky revocation tombstones + zero algorithm confusion, tear-free double-buffered TLS cert flips, zero-downtime dual-secret overlap, strict monotonic TOTP step & single-use recovery codes |
| **Persistence & Multi-Tenancy (9)** | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation` | Zero lost updates across tx rollbacks, no phantom outbox publishes, LIFO savepoints, fail-closed schema checksum drift, zero cleartext PG under `PG_SSL_REQUIRE`, dirty cancelled tx socket eviction, zero cross-tenant RLS leaks |
| **Locks, Quotas & Cache (3)** | `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` | Epoch-fenced mutual exclusion, quota ceiling conservation, O(1) epoch invalidation with zero stale L1 reads |
| **Queues & Workflows (5)** | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `WorkflowSignal`, `WorkflowBudgetCancel` | Monotonic `lease_epoch` zombie rejection, atomic parent->child handoff, cancel-safe lease release, zero-lost-wakeup signals, hard AI/Agent budget ceiling |
| **Mesh & Realtime (7)** | `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` | Dual-epoch single HalfOpen probe + cancel unwind, zero permit leaks on cancel, milli-token conservation, fenced idempotency replay, atomic stream offsets, `conn_gen` FD-reuse safety |

---

## Chapter 17 · Counterexample Forensics: 5 Real Bugs Caught Before Production

Reading concrete state-machine traces builds intuition faster than abstract advice. Below are five real failure interleavings modeled in `specs/tla/*.tla`, showing the exact broken state sequence, the exact TLA+ invariant violated, and the exact K guard that eliminates the trace.

### Forensics #1 · Stale Worker ACK Double-Counting a Batch (`JobQueueLease.tla`)

- **Real Invariants** (`specs/tla/JobQueueLease.tla:120-124`):
  ```tla
  BatchCountAtMostOne  == batchDone <= 1
  BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
  ```
- **Broken Interleaving (without `AND lease_epoch = ?`)**:
  - `State 1`: `status = "running", leaseEpoch = 1, worker1 = (running, ep=1), batchDone = 0`.
  - `State 2` (`LeaseExpire`): Lease expires; `status = "pending"`. Worker 2 claims: `status = "running", leaseEpoch = 2, worker2 = (running, ep=2)`.
  - `State 3`: Worker 2 finishes and runs `UPDATE _kboot_jobs SET status = 'completed' WHERE id = ?` -> `batchDone = 1`.
  - `State 4`: Worker 1 wakes up from a slow HTTP call and executes its own unfenced `UPDATE` -> increments `batchDone = 2`!
  - **Violated**: `BatchCountAtMostOne` (`batchDone = 2 > 1`) — triggering downstream batch-complete webhooks twice.
- **KBoot Fix** (`kboot_queue.k:1069`): Every `job_lease_complete` and `job_lease_fail` requires `WHERE id = ? AND status = 'running' AND lease_epoch = ?` and checks `sqlite_changes(db.handle) == 1`. State 4 modifies 0 rows and is discarded.

### Forensics #2 · Permanently Wedged `HalfOpen` Circuit Breaker (`AsyncFanoutTimeout.tla`)

- **Real Invariants** (`specs/tla/AsyncFanoutTimeout.tla:215-227`):
  ```tla
  HalfOpenProbeBounded     == halfOpenInFlight <= MaxHalfOpenProbes
  HalfOpenProbeNeverLeaked == (cbState = "HalfOpen" /\ activeProbes = 0) => (halfOpenInFlight = 0)
  OpenSocketsZeroWhenIdle  == (activeChildren = 0) => (openSockets = 0)
  ```
- **Broken Interleaving (accounting placed after `await`)**:
  - `State 1`: Breaker moves `Open -> HalfOpen`; `cb_allow_token` sets `halfOpenInFlight = 1`, admits Probe A.
  - `State 2` (`FireTimeout`): Outer `tasks::timeout` cancels Probe A while suspended inside `await net::read_async(...)`.
  - `State 3`: Code after `await` (`cb_record_failure_token`) never executes. `activeProbes` drops to `0`, but `halfOpenInFlight` remains `1`.
  - **Violated**: `HalfOpenProbeNeverLeaked` — every subsequent caller sees `halfOpenInFlight == MaxHalfOpenProbes` and is rejected forever even after the upstream recovers.
- **KBoot Fix**: Attach an RAII `using` guard carrying `(admitted_state, admitted_epoch)` so `dispose()` runs unconditionally on timeout unwind, decrementing `halfOpenInFlight`, closing the socket (`OpenSocketsZeroWhenIdle`), and calling `kboot_mesh::cb_record_failure_token`.

### Forensics #3 · Stale CDN Snapshot Resurrecting a Revoked JWKS Key (`JwksKeyRotation.tla`)

- **Real Invariants** (`specs/tla/JwksKeyRotation.tla:78-87`):
  ```tla
  NoRevokedKeyResurrection    == (active \intersect revoked) = {}
  NoStaleOrAlgConfusionAccept == badAccept = FALSE
  ```
- **Broken Interleaving (wholesale array replacement on refresh)**:
  - `State 1`: Key `k1` is active (`active = {"k1"}, revoked = {}`).
  - `State 2`: Security revokes `k1` (`active = {}, revoked = {"k1"}`).
  - `State 3`: Scheduled JWKS refresh fetches from a lagging CDN edge node whose JSON still lists `k1`; naive refresh overwrites `active := {"k1"}`.
  - **Violated**: `NoRevokedKeyResurrection` (`active \intersect revoked = {"k1"}`), allowing forged JWTs signed by compromised `k1` to pass authentication again.
- **KBoot Fix** (`kboot_auth.k:1569`): `kboot_auth::JwksKeyRing` stores sticky `revoked = true` tombstones per `kid`. `jwks_refresh_json` filters out every tombstoned `kid` before activating keys and pins exact `alg` (`ES256`/`EdDSA`) per entry.

### Forensics #4 · Failed `ROLLBACK` Poisoning an Async PG Connection Pool (`PgAsyncTxGuard.tla`)

- **Real Invariants** (`specs/tla/PgAsyncTxGuard.tla:173-182`):
  ```tla
  NoDoubleFinalize         == ~(commits > 0 /\ rollbacks > 0) /\ commits <= 1 /\ rollbacks <= 1
  CleanConnectionOnRelease == (leaseState = "idle") => (~txActive /\ ~dirtySocket)
  EvictOnDirtyRollback     == dirtySocket => (leaseState # "idle")
  ```
- **Broken Interleaving (returning socket to idle after failed rollback)**:
  - `State 1` (`AcquireLease` -> `BeginTx`): Request A checks out slot #3, sends `BEGIN` and `INSERT INTO ledger ...` (`txActive = TRUE`).
  - `State 2` (`DisposeRollbackDirty`): Request A cancels; `dispose(tx)` sends `ROLLBACK`, which fails (`pg_exec_simple < 0`) due to transient TCP stall. `dirtySocket = TRUE`.
  - `State 3`: Naive pool ignores `dirtySocket` and places slot #3 back into `leaseState = "idle"`.
  - **Violated**: `CleanConnectionOnRelease` and `EvictOnDirtyRollback` — Request B inherits Request A's open/aborted PostgreSQL transaction state!
- **KBoot Fix** (`kboot_orm.k:7126-7142`): `PgAsyncTxGuard.dispose()` sets `tx.dirty_socket = true` on any rollback failure, and `kboot_orm::pg_async_lease_apply_tx(lease, tx)` flips `lease.broken = true` so `pg_async_lease_release` closes and evicts the socket (`ReleaseEvictDirty`) before reconnecting cleanly.

### Forensics #5 · Cyclic `@Injectable` Graph Overflowing Stack (`DiGraphResolution.tla`)

- **Real Invariants** (`specs/tla/DiGraphResolution.tla:114-123`):
  ```tla
  NoCycleAccepted         == \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])
  OverrideTakesPrecedence == (resolvedViaProd \intersect OverrideKeys) = {}
  StackCleanOnDone        == (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)
  ```
- **Broken Interleaving (recursive resolution without active stack)**:
  - `State 1`: Service `A` injects `B`; Service `B` injects `A`.
  - `State 2`: Naive recursive `di_resolve<A> -> di_resolve<B> -> di_resolve<A>` recurses unboundedly until stack overflow (or returns a half-constructed struct).
- **KBoot Fix** (`kboot_config.k:1697-1786`): `kboot_config::DiSession` allocates a 192-byte atomic slab (`24 x i64` words) storing `active_stack[16]` of 63-bit non-zero FNV-1a hashes. `di_push_key` scans `active_stack[0..depth]` before every recursive edge, rejecting duplicates immediately with `DI_ERR_CYCLE` (`2`) and bounding depth at `DI_MAX_DEPTH = 16`, while `defer di_pop_key(di)` guarantees `Len(activeStack) == 0` on both normal completion and abort (`StackCleanOnDone`).

---

## Chapter 18 · Multi-Process Race Storms, Observability & Production Runbook

### 18.1 Verification Beyond Unit Tests: Race Storms, Fuzzing, Soak & Local KAct CI

Model checking proves protocol logic; native stress suites prove the compiled machine code and OS kernel interactions hold under load:

| Target | Command | What It Exercises |
| :--- | :--- | :--- |
| **5-Process `kpm` Race Storm** | `make test-kpm-race` | Launches 5 simultaneous OS processes hammering one SQLite WAL file across `DistributedLock`, `JobQueueLease`, `IdempotencyInbox`, `QuotaReservation`, and `OptimisticLock` CAS — verifying zero unhandled `SQLITE_BUSY`, zero double-claims, and exact accounting conservation |
| **Adversarial Protocol Fuzzing** | `make test-fuzz` | Feeds malformed HTTP/1.1 frames, conflicting `Transfer-Encoding`/`Content-Length` smuggling payloads, oversized Gzip zip bombs, deep JSON nesting, fragmented WebSocket frames, and mutated JWT/TOTP tokens — asserting zero panics and zero leaks |
| **Sustained Soak & Drain** | `make test-soak` | Drives continuous Keep-Alive + Gzip + SSE traffic while injecting `SIGTERM` graceful drains — asserting zero dropped in-flight responses and flat RSS |
| **Local GitHub Actions CI** | `make ci-kact` | Runs the complete 5-job `.github/workflows/ci.yml` locally via `kact` (`pure-k-check`, `kboot audit`, 13 packages + 4 examples + fuzz, all 34 TLA+ specs, docs site 0 broken links / 0 stale API symbols) |

### 18.2 Zero-Allocation W3C Trace Context, OTLP Batching & Prometheus Metrics

Production observability requires end-to-end trace propagation without allocating heavy telemetry SDK objects on every request:

```k
// Trace propagation + RAII SpanGuard + Prometheus latency histogram
let tc = kboot_config::w3c_child_context(req.header("traceparent"));
var out_tp: u8[>..] = [];
kboot_config::w3c_format_traceparent(tc, out_tp);
let _ = resp.header("traceparent", out_tp[..]);

using var span = kboot_config::span_start("orders-api", "orders.create", tc);
let t0_ns = clock_ns();
let order, err = await kboot_ddd::dispatch_command<kboot_models::Order>(ctx, cmd);
let elapsed_us = (clock_ns() - t0_ns) / 1000;

kboot_config::metric_inc(metrics, "orders_create_total", 1);
if !err.is_ok() {
    kboot_config::span_mark_error(span, err.code[..]);
    kboot_config::metric_inc(metrics, "orders_create_errors_total", 1);
}
let _ = kboot_config::span_finish_into(span, otlp_batcher);
```

- `kboot_config::w3c_child_context` (`kboot_config.k:1334`) validates incoming `00-<32hex>-<16hex>-<flags>`, preserves `trace_id`, and mints a CSPRNG child `span_id` (or creates a new root context if missing/malformed).
- `kboot_config::OtlpBatcher` (`kboot_config.k:1037`) formats batches into OTLP JSON (`otlp_batch_render_json`) without per-attribute heap maps.
- `kboot_config::LatencyHistogram` (`kboot_config.k:697`) and `kboot_config::metric_inc` (`kboot_config.k:630`) feed `/metrics` with O(1) Prometheus text exposition.

### 18.3 Deterministic Feature Flags & Emergency Kill Switches (`FeatureFlagSet`)

`kboot_config::FeatureFlagSet` (`kboot_config.k:1444-1545`) delivers progressive rollouts with zero external SaaS network hops:

```k
var flags = kboot_config::FeatureFlagSet { .. };
let _ = kboot_config::flag_load_from_config(flags, cfg, "FLAG_");
let _ = kboot_config::flag_set(flags, "checkout_v2", true, 10);   // 10% deterministic rollout

// Hot path: O(1) evaluation, stable bucket per (flag_key, user_id)
if kboot_config::flag_is_enabled(flags, "checkout_v2", user_id[..]) {
    // Serve v2 checkout flow
}

// Emergency incident response: overrides all rollout % and allowlists instantaneously
let _ = kboot_config::flag_kill(flags, "checkout_v2", true);
```

Because `kboot_config::flag_rollout_bucket(flag_key, subject_id)` hashes `(flag_key, subject_id)` deterministically into `0..99`, a user in the 10% cohort stays consistently on v2 across requests and pods without sticky sessions.

### 18.4 Production Diagnostics & Operations Runbook

| Symptom / Pre-Deploy Check | Command / Endpoint | Root Cause & Actionable Verification |
| :--- | :--- | :--- |
| **Architecture & naming audit** | `kboot audit` | Fails if any SQL/ORM call appears in `kboot_routes::*`, or if `@Command`/`@Query`/`@DomainEventMeta`/`@Table`/`@JsonName` violates naming rules |
| **Toolchain & lockfile check** | `kboot doctor` | Validates `klang >= 0.8.3`, native `sqlite3`/TLS symbols, `kpm` supervisor, and `k.lock` consistency |
| **Kubernetes probes** | `GET /healthz` vs `GET /readyz` | `/healthz` reports liveness only; `/readyz` flips to `503` immediately upon `SIGTERM` drain or failing `@HealthCheck` so ingress stops routing new requests while in-flight requests drain |
| **Tail latency spikes / saturation** | `GET /metrics` | Correlate `LatencyHistogram` p99 with `PgAsyncPool` (`active` vs `idle` + `timeouts`), `Bulkhead` (`waiters` + `rejected`), and `CircuitBreaker` state transitions |
| **Boot refusal: `migration_checksum_drift`** | Startup logs | Someone edited an already-applied migration SQL file; restore original file verbatim and append a new forward migration following `UpgradeRollback` expand -> verify -> contract |
| **Repeated job retries / lease expiry** | Query `_kboot_jobs.lease_epoch` | Handler p99 duration exceeds `lease_ms`; raise `lease_ms` or reduce batch size inside the job handler |
| **Pool connection exhaustion under cancel storms** | Check `PgAsyncPool` `stale_rej` / evictions | Verify every transaction scope calls `pg_async_lease_apply_tx(lease, tx)` before `pg_async_lease_release` and confirm upstream PostgreSQL `idle_in_transaction_session_timeout` |

---

Back to **[《KBoot via K》 Preface & Reading Map](index.md)** · Explore **[34 TLA+ Verification Proofs →](../verification.md)**
