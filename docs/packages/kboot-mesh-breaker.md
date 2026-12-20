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

- Previous: [Discovery & RPC](kboot-mesh.html) · Next: [Idempotency-Key & Inbox](kboot-mesh-idempotency.html)
