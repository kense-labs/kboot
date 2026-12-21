# `kboot-mesh`: Three-State `CircuitBreaker` & Half-Open Epoch Fencing

> **Source**: `packages/kboot-mesh/kboot_mesh.k` (L218–L409)  
> **Formal Proof**: `specs/tla/CircuitBreaker.tla` (`HalfOpenProbeCap`, `StaleOutcomeFenced`, `CleanRecovery`)

## 1. Epoch-Fenced Circuit Breaker API

`CircuitBreaker` transitions `Closed(0) -> Open(1) -> HalfOpen(2) -> Closed(0)`. Every admitted call receives `(admitted_state, admitted_epoch)` so a late timeout from an earlier `Closed` epoch never trips a recovering `HalfOpen` probe:

| API | Signature | Purpose |
| :--- | :--- | :--- |
| `cb.call(now_ms) { ... }` | `call<Body>(cb&, now_ms) -> DomainError` | Recommended scoped wrapper — auto-admits token and records fenced success/failure |
| `cb_allow_token` | `cb_allow_token(cb&, now_ms, state&, epoch&) -> bool` | Enforces strict single-probe cap in `HalfOpen` |
| `cb_record_success_token` / `cb_record_failure_token` | Fenced outcome reporters | Discards stale epochs safely |
| `is_retryable_status` / `is_circuit_failure_status` | HTTP status classifiers | Distinguishes 5xx infrastructure failures from 4xx client errors |

```k
var cb = CircuitBreaker { failure_threshold: 3, open_cooldown_ms: 5000, .. };
let err = cb.call(kboot_ddd::now_ms()) { call_upstream(db) };
```

## 2. Cancel-Safe Async `Bulkhead`, Resilient Traced RPC & Async OTLP/JWKS

Formally verified by `specs/tla/AsyncBulkheadIsolation.tla` (`BoundedInFlight`, `ExactPermitConservation`, `ExactWaiterConservation`, `NeverFreedWhileInUse`):

- **Bulkhead Isolation (`using`/`dispose()`)**: `using var bh = kboot_mesh::bulkhead_open(16);` + `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, 200);` enforces strict concurrency caps with deterministic permit & waiter cleanup on normal exit, error, or mid-await `tasks::timeout` cancellation.
- **Resilient Traced Async RPC**: `mesh_call_with_traceparent(call, tc)` + `await mesh_call_resilient_async(call, bh, cb, now_ms, 200, 3, 10)` composes Bulkhead, W3C `traceparent`, `CircuitBreakerHandle`, and cooperative exponential backoff retries.
- **Async OTLP & Multi-Alg JWKS**: `otlp_make_export_call` + `await otlp_export_call_async` exports `OtlpBatcher` spans asynchronously; `jwks_remote_apply_json` + `jwks_remote_verify_multi` verifies both `ES256` and `EdDSA` while preserving sticky revocation tombstones.
- **Cancel-Safe `TokenBucket` & Full-Jitter `RetryPolicy`**: `using var tb = token_bucket_open(capacity, refill_per_sec);` + `token_bucket_try_take` / `await token_bucket_acquire_async` (formally verified by `specs/tla/TokenBucketLimiter.tla`) paired with AWS-style full-jitter exponential backoff `retry_delay_jitter_ms(policy, attempt_idx, seed)`.

- Previous: [Discovery & RPC](kboot-mesh.html) · Next: [Idempotency-Key & Inbox](kboot-mesh-idempotency.html)
