# Chapter 19 · Fail-Closed TLA+ / TLC 2.19 Methodology & 5 Real Counterexample Forensics

Unit tests exercise the schedules a developer already thought of; explicit-state model checking exhaustively explores every adversarial interleaving of threads, timeouts, crashes, and message delays. This chapter explains how TLC 2.19 explores state graphs in RAM, details KBoot's 5-gate fail-closed pipeline across all **34 TLA+ specifications**, and walks through five concrete counterexample traces with verbatim invariants and planted 1-line mutants.

---

## 19.1 How TLC 2.19 Explores State Graphs & The 5-Gate Fail-Closed Pipeline

TLC performs parallel **Breadth-First Search (BFS)** starting from `Init`, hashing every visited state vector into a compact 64-bit **fingerprint table** in RAM (`FPSet`). Because BFS visits states in increasing step depth, the first counterexample TLC discovers is guaranteed to be a **minimal-length shortest trace** from `Init` to the violated invariant.

KBoot runs every spec at two scales—fast `.cfg` in `make verify` and expanded `.large.cfg` (larger worker counts, epochs, and retry bounds) in `make verify-large`—enforcing five fail-closed gates:

1. **Source-Line Anchors (`anchors.sh`)**: Every state variable and action in `specs/tla/*.tla` binds to exact production lines (`\* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6`). Code drift fails CI before TLC even launches.
2. **Frozen Invariant Digests (`.frozen`)**: Each spec pairs with a `.frozen` SHA-256 lock over its `INVARIANT` block so no one can quietly weaken a failing invariant.
3. **Deadlock Detection Always On**: `-deadlock` is forbidden across all 34 `.cfg` and `.large.cfg` configs.
4. **Empty Queue & 100% Action Coverage**: PASS requires non-zero distinct states, zero pending BFS queue states, and **every TLA+ action firing at least once** (catching typos that disable an adversarial timeout or crash transition).
5. **Planted Mutant Kills**: Every safety invariant is tested against a deliberate 1-line mutant to prove the invariant actually catches the defect it claims to prevent.

---

## 19.2 Complete 34-Spec Verification Matrix

| Subsystem | TLA+ Specifications (34 Total) | Verified Safety Properties |
| :--- | :--- | :--- |
| **Runtime, Async & DI (6)** | `AsyncTaskCancelDispose`, `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `GracefulLifecycle`, `DiGraphResolution`, `AsyncWorkerPoolDrain` | Strict LIFO `using` unwind, zero dropped keep-alive/shutdown requests, reverse `@OnShutdown`, DAG acyclicity + `@Override` precedence, zero in-flight after drain |
| **Security & Crypto (4)** | `JwksKeyRotation`, `TlsCertRotation`, `ServiceCredentialRotation`, `TotpReplayGuard` | Sticky revocation tombstones, tear-free double-buffered TLS flips, dual-secret overlap, monotonic TOTP step & single-use recovery codes |
| **Persistence & Multi-Tenancy (9)** | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation` | Zero lost updates across rollbacks, no phantom outbox, LIFO savepoints, fail-closed checksum drift, zero cleartext PG under `PG_SSL_REQUIRE`, dirty tx eviction, zero cross-tenant RLS leaks |
| **Locks, Quotas & Cache (3)** | `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` | Epoch-fenced mutual exclusion, quota ceiling conservation, O(1) epoch invalidation |
| **Queues & Workflows (5)** | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `WorkflowSignal`, `WorkflowBudgetCancel` | `lease_epoch` zombie rejection, parent->child handoff, cancel-safe lease release, zero-lost-wakeup signals, AI budget ceiling |
| **Mesh & Realtime (7)** | `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` | Dual-epoch single HalfOpen probe + cancel unwind, zero permit leaks, milli-token conservation, fenced idempotency, atomic stream offsets, `conn_gen` FD-reuse safety |

---

## 19.3 Five Real Counterexample Forensics (Exact Formulas, Traces & Planted Mutants)

### 1. Stale Worker ACK Double-Counting a Batch (`specs/tla/JobQueueLease.tla:120-124`)
```tla
BatchCountAtMostOne  == batchDone <= 1
BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
```
- **Planted Mutant**: Remove `AND lease_epoch = ?` from `job_lease_complete` (`kboot_queue.k:1069`).
- **Shortest TLC Counterexample**:
  | Step | Action | `status` | `leaseEpoch` | `worker1` | `worker2` | `batchDone` |
  | :---: | :--- | :---: | :---: | :---: | :---: | :---: |
  | 1 | `Claim(w1)` | `running` | `1` | `ep=1` | `idle` | `0` |
  | 2 | `LeaseExpire` -> `Claim(w2)` | `running` | `2` | `ep=1` (stalled) | `ep=2` | `0` |
  | 3 | `Complete(w2)` | `completed` | `2` | `ep=1` (stalled) | `idle` | `1` |
  | 4 | `Complete(w1)` *(mutant!)* | `completed` | `2` | `idle` | `idle` | **`2` (VIOLATION!)** |
- **Production Guard**: `WHERE id = ? AND status = 'running' AND lease_epoch = ?` + `sqlite_changes == 1`.

### 2. Permanently Wedged `HalfOpen` Breaker Under Timeout (`specs/tla/AsyncFanoutTimeout.tla:215-227`)
```tla
HalfOpenProbeBounded     == halfOpenInFlight <= MaxHalfOpenProbes
HalfOpenProbeNeverLeaked == (cbState = "HalfOpen" /\ activeProbes = 0) => (halfOpenInFlight = 0)
OpenSocketsZeroWhenIdle  == (activeChildren = 0) => (openSockets = 0)
```
- **Planted Mutant**: Place `cb_record_failure_token` *after* `await net::read_async` instead of inside `dispose()`.
- **Shortest TLC Counterexample**: `Open -> HalfOpen` (`halfOpenInFlight = 1, activeProbes = 1`) -> `FireTimeout` cancels child -> `activeProbes = 0` while `halfOpenInFlight = 1` forever. **Violates `HalfOpenProbeNeverLeaked`** and permanently blackholes the upstream.
- **Production Guard**: RAII `using` guard carrying `(admitted_state, admitted_epoch)` closes socket and invokes `cb_record_failure_token` unconditionally on cancel unwind.

### 3. Stale CDN Resurrecting a Revoked JWKS Key (`specs/tla/JwksKeyRotation.tla:78-87`)
```tla
NoRevokedKeyResurrection    == (active \intersect revoked) = {}
NoStaleOrAlgConfusionAccept == badAccept = FALSE
```
- **Planted Mutant**: Replace `active` wholesale with fetched CDN JSON instead of intersecting against sticky `revoked` tombstones.
- **Shortest TLC Counterexample**: `active={"k1"}` -> `Revoke("k1")` (`active={}, revoked={"k1"}`) -> `StaleRefresh` sets `active={"k1"}`. **Violates `NoRevokedKeyResurrection`**.
- **Production Guard** (`kboot_auth.k:1569`): Sticky `revoked = true` tombstones in `JwksKeyRing` block resurrection permanently.

### 4. Failed `ROLLBACK` Poisoning `PgAsyncPool` (`specs/tla/PgAsyncTxGuard.tla:173-182`)
```tla
NoDoubleFinalize         == ~(commits > 0 /\ rollbacks > 0) /\ commits <= 1 /\ rollbacks <= 1
CleanConnectionOnRelease == (leaseState = "idle") => (~txActive /\ ~dirtySocket)
EvictOnDirtyRollback     == dirtySocket => (leaseState # "idle")
```
- **Planted Mutant**: Skip calling `pg_async_lease_apply_tx(lease, tx)` before `pg_async_lease_release`.
- **Shortest TLC Counterexample**: `AcquireLease` -> `BeginTx` (`txActive=TRUE`) -> `DisposeRollbackDirty` (`pg_exec_simple < 0`, `dirtySocket=TRUE`) -> `ReleaseCleanToPool` (`leaseState="idle"`). **Violates `CleanConnectionOnRelease` & `EvictOnDirtyRollback`**.
- **Production Guard** (`kboot_orm.k:7126-7142`): `pg_async_lease_apply_tx` sets `lease.broken = true` on `tx.dirty_socket || tx.active`, closing and evicting the TCP socket.

### 5. Cyclic `@Injectable` Graph Overflowing Stack (`specs/tla/DiGraphResolution.tla:114-123`)
```tla
NoCycleAccepted         == \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])
OverrideTakesPrecedence == (resolvedViaProd \intersect OverrideKeys) = {}
StackCleanOnDone        == (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)
```
- **Planted Mutant**: Omit `active_stack[0..depth]` scan inside `di_push_key`.
- **Shortest TLC Counterexample**: `PushKey("A")` -> `PushKey("B")` -> `PushKey("A")` -> duplicate key on `activeStack` (`NoCycleAccepted` violated).
- **Production Guard** (`kboot_config.k:1697-1786`): `DiSession` 192B slab (`active_stack[16]` of 63-bit FNV-1a hashes) rejects cycles immediately (`DI_ERR_CYCLE`) and cleans the stack via `defer di_pop_key(di)`.

---

Next: **[Chapter 20 · Multi-Process Race Storms, L1 Observability (`203M ops/s`) & Ops Runbook →](ch20-race-storms-observability-runbook.md)**
