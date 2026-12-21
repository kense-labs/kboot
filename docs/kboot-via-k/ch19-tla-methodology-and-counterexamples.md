# Chapter 19 · Fail-Closed TLA+ / TLC 2.19 Methodology & 5 Real Counterexample Forensics

Unit tests exercise the schedules a developer remembered to write; exhaustive model checking explores every adversarial interleaving of threads, timers, crashes, and message delays. This chapter details KBoot's 5-gate fail-closed TLC 2.19 verification pipeline, summarizes all **34 verified TLA+ specifications**, and walks through five concrete counterexample traces with exact formulas from `specs/tla/*.tla`.

---

## 19.1 The 5-Gate Fail-Closed Verification Pipeline (`make verify` & `make verify-large`)

1. **Source-Line Anchors (`anchors.sh`)**: Every state variable and action in `specs/tla/*.tla` binds directly to production K lines (`\* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6`). Drift between code and spec fails CI before TLC runs.
2. **Frozen Invariant Digests (`.frozen`)**: Each spec pairs with a `.frozen` SHA-256 digest locking its `INVARIANT` block so no one can quietly weaken a failing safety check.
3. **Deadlock Detection Always On**: `-deadlock` is forbidden across all `.cfg` and `.large.cfg` files.
4. **Empty Unexplored Queue & 100% Action Coverage**: PASS requires non-zero distinct states, zero pending states, and every declared TLA+ action firing at least once.
5. **Planted Mutant Kills**: Every invariant is tested against an injected defect mutant to prove it actually catches the bug it models.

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

## 19.3 Five Real Counterexample Forensics (Exact TLA+ Invariants & Traces)

### 1. Stale Worker ACK Double-Counting a Batch (`specs/tla/JobQueueLease.tla:120-124`)
```tla
BatchCountAtMostOne  == batchDone <= 1
BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
```
- **Broken Trace**: `State 1` Worker 1 claims (`leaseEpoch=1, batchDone=0`) -> `State 2` (`LeaseExpire`) Worker 2 reclaims (`leaseEpoch=2`) -> `State 3` Worker 2 completes (`batchDone=1`) -> `State 4` Worker 1 wakes up and runs unfenced `UPDATE`, incrementing `batchDone=2`. **Violates `BatchCountAtMostOne`**.
- **Guard** (`kboot_queue.k:1069`): `WHERE id = ? AND status = 'running' AND lease_epoch = ?` + `sqlite_changes == 1`.

### 2. Permanently Wedged `HalfOpen` Breaker Under Timeout (`specs/tla/AsyncFanoutTimeout.tla:215-227`)
```tla
HalfOpenProbeBounded     == halfOpenInFlight <= MaxHalfOpenProbes
HalfOpenProbeNeverLeaked == (cbState = "HalfOpen" /\ activeProbes = 0) => (halfOpenInFlight = 0)
OpenSocketsZeroWhenIdle  == (activeChildren = 0) => (openSockets = 0)
```
- **Broken Trace**: `State 1` `Open -> HalfOpen` (`halfOpenInFlight=1`) -> `State 2` (`FireTimeout`) outer `tasks::timeout` cancels probe during `await net::read_async` -> `State 3` post-`await` failure hook skipped; `activeProbes=0` while `halfOpenInFlight=1` forever. **Violates `HalfOpenProbeNeverLeaked`**.
- **Guard**: `using` RAII guard carrying `(admitted_state, admitted_epoch)` closes socket and invokes `cb_record_failure_token` on cancel unwind.

### 3. Stale CDN Resurrecting a Revoked JWKS Key (`specs/tla/JwksKeyRotation.tla:78-87`)
```tla
NoRevokedKeyResurrection    == (active \intersect revoked) = {}
NoStaleOrAlgConfusionAccept == badAccept = FALSE
```
- **Broken Trace**: `State 1` `k1` active -> `State 2` `k1` revoked -> `State 3` periodic refresh fetches lagging CDN edge JSON containing `k1` and overwrites `active := {"k1"}`. **Violates `NoRevokedKeyResurrection`**.
- **Guard** (`kboot_auth.k:1569`): Sticky `revoked = true` tombstones in `JwksKeyRing` filter out revoked `kid`s across all future refreshes.

### 4. Failed `ROLLBACK` Poisoning `PgAsyncPool` (`specs/tla/PgAsyncTxGuard.tla:173-182`)
```tla
NoDoubleFinalize         == ~(commits > 0 /\ rollbacks > 0) /\ commits <= 1 /\ rollbacks <= 1
CleanConnectionOnRelease == (leaseState = "idle") => (~txActive /\ ~dirtySocket)
EvictOnDirtyRollback     == dirtySocket => (leaseState # "idle")
```
- **Broken Trace**: `State 1` Request A runs `BEGIN` + `INSERT` -> `State 2` (`DisposeRollbackDirty`) cancel triggers `dispose(tx)` whose sync `ROLLBACK` fails (`dirtySocket=TRUE`) -> `State 3` naive pool returns slot to `"idle"`. **Violates `CleanConnectionOnRelease` & `EvictOnDirtyRollback`**.
- **Guard** (`kboot_orm.k:7126-7142`): `pg_async_lease_apply_tx` sets `lease.broken = true` on `tx.dirty_socket || tx.active`, closing and evicting the socket on release.

### 5. Cyclic `@Injectable` Graph Overflowing Stack (`specs/tla/DiGraphResolution.tla:114-123`)
```tla
NoCycleAccepted         == \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])
OverrideTakesPrecedence == (resolvedViaProd \intersect OverrideKeys) = {}
StackCleanOnDone        == (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)
```
- **Broken Trace**: `A` injects `B`, `B` injects `A` -> unbounded recursive `di_resolve` overflows OS stack.
- **Guard** (`kboot_config.k:1697-1786`): `DiSession` 192B slab (`active_stack[16]` of 63-bit FNV-1a hashes) rejects cycles immediately (`DI_ERR_CYCLE`) and unwinds via `defer di_pop_key(di)`.

---

Next: **[Chapter 20 · Multi-Process Race Storms, L1 Observability (`203M ops/s`) & Ops Runbook →](ch20-race-storms-observability-runbook.md)**
