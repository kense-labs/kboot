# Part V · Formal Verification Forensics & Production Engineering

> **First Principle**: Unit tests sample the schedules you already imagined; model checking exhaustively explores the adversarial schedules you never imagined. Treat every concurrency primitive as guilty until a fail-closed TLC proof, a planted mutant kill, and a live multi-process race storm acquit it.

---

## Chapter 16 · Fail-Closed TLA+ / TLC 2.19 Methodology & The 34-Spec Matrix

### 16.1 Why Most Formal Specs Rot—and How KBoot Prevents Spec Drift

Writing a TLA+ specification in a separate slide deck is useless if the production code evolves away from it six weeks later. KBoot enforces a **fail-closed 5-gate verification pipeline** (`make verify` and `make verify-large` in `Makefile`):

1. **Source Anchors (`anchors.sh`)**: Every state variable and action in `specs/tla/*.tla` carries an explicit anchor comment (`\* anchor <Var>: <file>:<lines>@<commit>`). Before TLC even launches, `anchors.sh` verifies every referenced file, line range, and symbol against the live K source tree—any silent code drift fails CI immediately.
2. **Frozen Invariants (`.frozen`)**: Each spec ships with a `.frozen` SHA-256 lock over its `INVARIANT` definitions. Nobody can "fix" a failing model check by quietly deleting or weakening an invariant.
3. **Deadlock Detection Always On**: Every `.cfg` and `.large.cfg` runs TLC 2.19 with deadlock checking enabled (`-deadlock` is forbidden). A protocol that avoids corruption only by wedging forever fails immediately.
4. **100% Action Coverage**: A PASS verdict requires non-zero distinct states, an empty unexplored queue, and **every single TLA+ action firing at least once**—catching typos that accidentally disable an adversarial branch.
5. **Planted Mutant Kills**: Every invariant is tested against a deliberate code/spec mutant to prove the invariant actually catches the bug it claims to prevent.

### 16.2 The Complete 34-Spec Verification Matrix

| Subsystem | TLA+ Specifications (34 Total) | Core Safety Properties Proven |
| :--- | :--- | :--- |
| **Runtime, Async & DI (6)** | `AsyncTaskCancelDispose`, `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `GracefulLifecycle`, `DiGraphResolution`, `AsyncWorkerPoolDrain` | Strict LIFO `using` unwind on cancel, zero dropped keep-alive/shutdown requests, reverse `@OnShutdown` order, DAG acyclicity + scope isolation, zero in-flight after drain |
| **Security & Crypto (4)** | `JwksKeyRotation`, `TlsCertRotation`, `ServiceCredentialRotation`, `TotpReplayGuard` | Sticky revocation tombstones, tear-free double-buffered TLS cert flips, zero-downtime dual-secret overlap, strict monotonic TOTP step & single-use recovery codes |
| **Persistence & Multi-Tenancy (9)** | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation` | Zero lost updates, no phantom outbox publishes, LIFO savepoints, fail-closed schema checksum drift, no cleartext PG under `PG_SSL_REQUIRE`, dirty cancelled tx eviction, zero cross-tenant RLS leaks |
| **Locks, Quotas & Cache (3)** | `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` | Epoch-fenced mutual exclusion, budget ceiling conservation, O(1) epoch invalidation with zero stale L1 reads |
| **Queues & Workflows (5)** | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `WorkflowSignal`, `WorkflowBudgetCancel` | Monotonic `lease_epoch` zombie rejection, atomic parent→child handoff, cancel-safe lease release, zero-lost-wakeup signals, hard AI/Agent budget ceiling |
| **Mesh & Realtime (7)** | `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` | Single HalfOpen probe + epoch fencing, zero permit leaks on cancel, milli-token conservation, fenced idempotency replay, atomic stream offsets, `conn_gen` FD-reuse safety |

---

## Chapter 17 · Counterexample Forensics: 5 Real Bugs Caught Before Production

The best way to internalize distributed systems design is to read real TLC counterexample traces. Below are 5 failure interleavings that break conventional frameworks—and the exact structural guards KBoot uses to make each unreachable.

### Forensics #1 · Stale Worker ACK Corrupting a Reclaimed Job (`JobQueueLease.tla`)
- **Broken Interleaving**:
  1. `State 1`: Worker 1 claims `job_42` (`status = running`).
  2. `State 2`: Lease expires (`now >= lease_until`); Worker 2 reclaims `job_42`.
  3. `State 3`: Worker 1 wakes up from a slow HTTP call and commits `SET status = 'done' WHERE id = 42`.
  4. **Invariant Violated**: Worker 2 is still executing side effects while the queue believes `job_42` is finished (or retried concurrently).
- **KBoot Fix**: `lease_epoch` increments on every claim, and `kboot_queue::job_lease_complete` / `job_lease_fail` require `AND lease_epoch = ?`. Worker 1's State-3 write matches 0 rows.

### Forensics #2 · Permanently Wedged `HalfOpen` Breaker Under Timeout (`AsyncFanoutTimeout.tla`)
- **Broken Interleaving**:
  1. `State 1`: Breaker transitions `Open → HalfOpen`, sets `half_open_in_flight = 1`, admits Probe A.
  2. `State 2`: Caller's `tasks::timeout` fires and cancels Probe A mid-socket-read.
  3. `State 3`: Because `cb_record_failure` sat *after* `await http_get(...)`, it never runs!
  4. **Invariant Violated**: `half_open_in_flight` stays `1` forever; every future request sees `HalfOpen` full and the service never recovers even after the upstream heals.
- **KBoot Fix**: Attach an `using` guard carrying `(admitted_state, admitted_epoch)` so `dispose()` unconditionally decrements `half_open_in_flight` and invokes `kboot_mesh::cb_record_failure_token` on cancel unwind.

### Forensics #3 · Stale CDN Snapshot Resurrecting a Compromised JWKS Key (`JwksKeyRotation.tla`)
- **Broken Interleaving**:
  1. `State 1`: Security incident revokes `kid = "k-2026-01"` on the API gateway.
  2. `State 2`: 10 seconds later, periodic JWKS refresh hits a lagging CDN edge node whose JSON still contains `"k-2026-01"`.
  3. `State 3`: A naive refresh replaces the in-memory key table wholesale—**resurrecting `"k-2026-01"`**.
  4. **Invariant Violated**: Attacker's stolen JWT signed by `"k-2026-01"` is accepted again!
- **KBoot Fix**: `kboot_auth::JwksKeyRing` stores sticky tombstones (`revoked = true`). `jwks_refresh_json` checks tombstones before re-inserting any `kid`, guaranteeing revoked keys never resurrect.

### Forensics #4 · Cancelled `BEGIN` Transaction Poisoning an Async PG Pool (`PgAsyncTxGuard.tla`)
- **Broken Interleaving**:
  1. `State 1`: Request A acquires PG socket #3, executes `BEGIN` and `INSERT INTO ledger ...`.
  2. `State 2`: Client disconnects; `task_scope()` cancels Request A before `COMMIT`.
  3. `State 3`: A naive pool's `dispose()` returns socket #3 directly to the idle list (cannot `await ROLLBACK` synchronously).
  4. `State 4`: Request B checks out socket #3 and executes `SELECT` / `COMMIT`—**committing Request A's aborted rows under Request B's identity**!
- **KBoot Fix**: `kboot_orm::PgAsyncTxGuard.dispose()` marks `tx.dirty = true` whenever `tx.active == true`; `pg_async_lease_apply_tx` closes and evicts the socket from `PgAsyncPool`, forcing PostgreSQL to roll back cleanly on TCP `FIN`.

### Forensics #5 · Cyclic `@Injectable` Graph Stack Overflow (`DiGraphResolution.tla`)
- **Broken Interleaving**:
  1. `State 1`: Service A has `@Inject("B")`; Service B has `@Inject("A")`.
  2. `State 2`: Naive recursive `di_resolve("A") → di_resolve("B") → di_resolve("A")` overflows the stack—or worse, returns a half-initialized struct.
- **KBoot Fix**: `kboot_config::DiSession` maintains an explicit `active_stack` bitmask during DFS resolution (`DiGraphResolution.tla`: `AcyclicResolution`, `ScopedNeverCapturedBySingleton`). Any back-edge fails closed immediately with a deterministic cycle diagnostic, and `@Singleton` nodes are forbidden from capturing `@Scoped` dependencies.

---

## Chapter 18 · Multi-Process Race Storms, Observability & Production Runbook

### 18.1 Beyond Unit Tests: 5-Process Race, Fuzz & Soak Suites

Formal proofs validate the protocol model; live stress tests validate the compiled native machine code and OS kernel interactions:
- **5-Process `kpm` Race Storm (`make test-kpm-race`)**: Launches 5 concurrent KBoot processes hammering the exact same SQLite WAL database simultaneously—contending on `DistributedLock`, `JobQueueLease`, `IdempotencyInbox`, `QuotaReservation`, and `OptimisticLock` CAS updates—verifying zero `SQLITE_BUSY` unhandled failures, zero double-claims, and exact accounting conservation.
- **Adversarial Protocol Fuzzing (`make test-fuzz`)**: Feeds malformed HTTP/1.1 frames, chunked-encoding smuggling payloads, oversized Gzip zip bombs, invalid UTF-8 / JSON nesting bombs, RFC 6455 fragmented WebSocket frames, and mutated JWT/TOTP inputs to confirm zero panics and zero memory leaks.
- **Sustained Soak & Drain (`make test-soak`)**: Sustains keep-alive traffic while firing concurrent `SIGTERM` graceful drains, validating zero in-flight request drops and flat RSS memory.
- **Local GitHub Actions CI (`make ci-kact`)**: Runs the entire 5-job `.github/workflows/ci.yml` pipeline (`pure-k-check`, `audit`, unit + E2E + fuzz + race tests, all 34 TLA+ specs, and docs site link/API verification) locally via `kact` before pushing.

### 18.2 Zero-Allocation Observability: W3C Trace Context, OTLP & Prometheus

Every production request carries a trace without allocating external SDK objects:
1. **W3C `traceparent` Propagation**: `kboot_config::w3c_child_context(incoming_traceparent)` (`kboot_config.k:1334`) parses version `00-<32hex>-<16hex>-<flags>`, preserves `trace_id`, mints a fresh CSPRNG `span_id`, and formats outbound headers via `kboot_config::w3c_format_traceparent` (`kboot_config.k:1290`).
2. **RAII `SpanGuard` & `OtlpBatcher`**:
   ```k
   using var span = kboot_config::span_start("orders-api", "orders.create", tc);
   // ... execute command ...
   if !err.is_ok() { kboot_config::span_mark_error(span, err.code[..]); }
   let _ = kboot_config::span_finish_into(span, batcher);
   ```
   `kboot_config::OtlpBatcher` (`kboot_config.k:1037`) packs completed spans into OTLP JSON without heap churn, while `kboot_config::LatencyHistogram` (`kboot_config.k:697`) and `kboot_config::metric_inc` (`kboot_config.k:630`) feed Prometheus `/metrics` with sub-microsecond atomic bucket increments.

### 18.3 Deterministic Feature Flags & Kill Switches (`FeatureFlagSet`)

`kboot_config::FeatureFlagSet` (`kboot_config.k:1444`) enables safe progressive rollouts without external SaaS latency:
- `kboot_config::flag_load_from_config(set, cfg, "FLAG_")` hydrates flags from env/config at boot;
- `kboot_config::flag_set(set, "checkout_v2", true, rollout_pct = 10)` hashes `(flag_key, subject_id)` deterministically so a user never flickers between v1 and v2 across requests;
- `kboot_config::flag_is_enabled(set, "checkout_v2", user_id)` evaluates in O(1) memory;
- `kboot_config::flag_kill(set, "checkout_v2", true)` flips an instant emergency kill switch overriding all rollout percentages and allowlists.

### 18.4 Production Diagnostics & Operations Runbook

| Symptom / Check | Command or Endpoint | What to Look For |
| :--- | :--- | :--- |
| **Pre-deploy naming & architecture audit** | `kboot audit` | Zero DB calls in `kboot_routes::*`, valid `dotted.snake_case` commands/events, valid `@Table` / `@JsonName` conventions |
| **Environment & toolchain health** | `kboot doctor` | Verifies `klang >= 0.8.3`, SQLite3/TLS symbols, lockfile freshness (`k.lock`) |
| **Liveness vs Readiness split** | `GET /healthz` vs `GET /readyz` | `/healthz` stays `200` unless process wedged; `/readyz` flips to `503` immediately on `SIGTERM` drain or failing `@HealthCheck` |
| **Latency tail spikes / pool exhaustion** | `GET /metrics` | Check `LatencyHistogram` p99 buckets, `PgAsyncPool` `active` vs `idle` counts, `Bulkhead` `waiters`, and `CircuitBreaker` transitions |
| **Migration checksum refusal on boot** | `migration_checksum_drift` log | Never overwrite historical `.sql` files; add a forward corrective migration and follow `UpgradeRollback` expand→verify→contract |
| **Stuck job or zombie retries** | Inspect `_kboot_jobs.lease_epoch` | Confirm worker `lease_ms` exceeds p99 handler duration, or enable periodic heartbeat renewal |

---

Back to **[《KBoot via K》 Preface & Reading Map](index.md)** · Explore **[34 TLA+ Verification Proofs →](../verification.md)**
