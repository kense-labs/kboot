# KBoot × Kense OS Roadmap & Delivery Matrix

This document maps KBoot's architecture boundaries, completed deliverables, live E2E evidence, and formal verification coverage directly against Kense OS milestones (`M0`–`M6`).

## 1. Clear System Boundaries

| Layer | Kense OS Infrastructure | KBoot Framework Responsibility |
| :--- | :--- | :--- |
| Edge routing, TLS/mTLS, HTTP/2, gRPC, MaaS | `kfik` | Upstream HTTP/1.1 + WebSocket + SSE + health probes + `kboot export:kfik` ACL generation |
| High-throughput event streaming (2.17M msg/s) | `kmq` | `kboot-orm` Transactional Outbox + `kboot-mesh` atomic consumer offset ledger (`stream_consume_atomic`) |
| Object & artifact storage | `kfs` | SHA-256 artifact integrity verification (`artifact_verify_sha256`) |
| Runtime & local multi-service orchestration | `k3s` + `kact` | `kboot audit` + `kboot doctor` + `kboot export:kact` resource export |
| Identity & project authorization | `KAuth` + `KPolicy` | Pure-K ES256 JWKS (`kboot-auth`) + epoch-fenced `ProjectPolicyGate` |

## 2. Delivered Capabilities & Verification Matrix

| Phase | Package | Delivered APIs | Live E2E & Formal Proofs |
| :--- | :--- | :--- | :--- |
| **Phase 1 (M0–M1)** | `kboot-ddd` | `ProjectScope` validation, `tenant_epoch_check`, `AuditEntry`, `MeterReceipt` | `kboot-ddd` unit tests + `test_e2e_platform` |
| **Phase 1 (M0–M1)** | `kboot-orm` | Process-shared `DbPool`, PG16 RLS, SHA-256 chained audit & sealed export, idempotent metering, `pg_format_vector`, nested Savepoints (`TxScope`/`db_tx_nested`), auto-rollback test fixture, SHA-256 migrations, distributed migration lease lock, Expand/Verify/Contract upgrade rollback, two-phase `QuotaLedger`, **native async PG v3 SCRAM-SHA-256 (`PgAsyncConn`/`pg_connect_scram_only_async`/`pg_exec_simple_async`) & `using` RAII guards (`db_open_using`/`db_pool_open_using`/`db_stmt_using`/`PoolLease`/`TxGuard`/`MigrationLockGuard`)** | **Live PG16 RLS + Async SCRAM-SHA-256 + `using` guard auto-rollback/reset E2E** (`make test-pg-rls`) + **`TenantPoolIsolation` / `NestedTxSavepoint` / `MigrationLedger` / `UpgradeRollback` / `QuotaReservation`** |
| **Phase 1 (M1)** | `kboot-auth` | Pure-K ECDSA P-256 JWT, RFC 7517 `JwksKeyRing`, `ProjectPolicyGate`, OAuth2 PKCE S256, CSRF, KVault `OPS-01` zero-restart dual-key `ServiceCredentialRing` | `kboot-auth` unit tests + **`ServiceCredentialRotation.tla`** (290 large states PASS, 3/3 mutants killed) |
| **Phase 1 (M0)** | `kboot-cli` | `kboot audit [--workspace]`, `kboot export:kact`, `kboot export:kfik`, `kboot db:migrate [--dry-run]`, `kboot db:status`, `kboot db:seal` | `kboot-cli` unit tests + native CLI execution |
| **Phase 2 (M2–M3)** | `kboot-http` | W3C `traceparent` + `ProjectScope`, Pure-K RFC 8446 TLS 1.3 + mTLS + `TlsCertStore`, Actuator ops, compile-time TS SDK, Byte-Range (`206`/`416`/`304`), `obs_wrap_handler`, **Async-First non-blocking stack (`@Get`..`@Route` (sync escape hatch: `@GetSync`..`@RouteSync`)`, `Request`/`Response`/`AsyncHttpCall`, `AsyncServerHandle`/`AsyncPeerLease` graceful shutdown drain, `client_call_async`, async TLS 1.3 mTLS & SSE) & `using` guards (`TcpSocket`/`TlsCertStore`/`ReactorGuard`)** | `kboot-http` & `test_async_and_using` unit tests + **Live `tasks::join3` fan-out, graceful drain & async TLS 1.3 mTLS E2E** + **`TlsCertRotation` / `AsyncTaskCancelDispose` / `AsyncServerShutdownDrain`** |
| **Phase 2 (M2–M3)** | `kboot-realtime` | Tenant WS isolation & revocation, L1+L2 `LayeredCache` + SingleFlight, bidirectional WS tunnel proxy, **Async-First `AsyncRedisClient`/`AsyncLayeredCache` (`redis_connect_async`/`layered_cache_*_async`/`ws_tunnel_relay_frame_async`) & `using` guards (`RedisClient`/`AsyncRedisClient`/`WsTunnelGuard`)** | `kboot-realtime` unit tests + **Live Async Redis 8 + WS Tunnel E2E** + `WsHubLifecycle` + `LayeredCacheInvalidation` |
| **Phase 2 (M3–M4)** | `kboot-mesh` | `stream_consume_atomic`, `JwksRemoteCache`, live KMQ REST, Pure-K AWS SigV4 KFS client, `otlp_batch_flush_http`, streaming SSE LLM client, RAG, Pure-K SMTP & HMAC Webhook dispatcher, **Async-First cancel-safe `CircuitBreakerHandle` (`using var cb = cb_handle_new(...)` + `mesh_call_async`) & native async KMQ/KFS/OTLP/LLM SSE APIs** | `kboot-mesh` unit tests + **Live `tasks::timeout` HalfOpen probe cancel + Async KMQ/KFS/LLM SSE E2E** + **`StreamConsumerOffset` / `AsyncFanoutTimeout`** |
| **Phase 3 (M5)** | `kboot-config` | `OtlpBatcher`, Prometheus metrics, redacted diagnostics, dynamic log level, `MdcContext`, **`LatencyHist` & KMQ lag alert evaluator (`obs_check_lag_alert`)** | `kboot-config` unit tests + live OTLP batch flush E2E |
| **Phase 4 (M6)** | `kboot-workflow` / `kboot-queue` | AI/Agent budget guard & cancel (`wf_budget_charge`/`wf_run_guarded_step`), KTrain resumable checkpoint runner, KAgent immutable decision executor, **`@Job` + `JobLeaseGuard` cancel-safe lease unwind, `@WorkflowDef` + `wf_wait_signal_async` + `WorkflowRunGuard`** | `kboot-workflow` / `kboot-queue` / `test_async_and_using` tests + **`WorkflowBudgetCancel` / `AsyncJobLeaseCancel`** |

## 3. Reproducing All Verification Gates

```bash
make pure-k-check lock test test-examples test-e2e build-cli
make test-pg-rls
make test-live-infra
make verify
make verify-large
make test-kpm-race && make test-dev-server
./build/kboot audit --dir .
```
