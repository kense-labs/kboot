# Changelog

All notable changes to KBoot are documented in this file following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and Semantic Versioning.

## [1.2.0] - 2026-12-21

### Added
- **Async-First & `using`/`dispose()` Runtime**: Primary decorators target `async fn` (`@Get`..`@Route`, `@AuthGuard`, `@CommandHandler`, `@QueryHandler`, `@EventListener`, `@Job`, `@Scheduled`, `@WorkflowDef`, `@HealthCheck`, `@Traced`, `@RpcEndpoint`), with explicit `*Sync` escape hatches.
- **HTTP/1.1 Keep-Alive Reuse & Graceful Drain**: `read_request_async_ka` / `write_response_async_ka` with pipelined carry buffer, RFC 9110 `HEAD` suppression, configurable `AppSettings` / `KBOOT_KEEPALIVE_*` tuning, and `specs/tla/AsyncKeepAliveDrain.tla`.
- **PostgreSQL `SSLRequest` + Pure-K TLS 1.3 (`kboot-orm`)**: `PgTlsConn`, `PG_SSL_DISABLE` / `PG_SSL_PREFER` / `PG_SSL_REQUIRE` (fail-closed zero downgrade), `pg_connect_tls_async`, `pg_tls_exec_simple_async`, and `specs/tla/PgTlsHandshake.tla`.
- **Cancel-Safe Async PostgreSQL Connection Pool & Zero-Reflection Projections (`kboot-orm`)**: `PgAsyncPool` / `PgAsyncLease` (`specs/tla/PgAsyncPool.tla`), `query_as<T>` / `query_one_as<T>`, and transactional `insert_batch<T>`.
- **Multi-Algorithm OIDC JWKS (`ES256` + `EdDSA`) (`kboot-auth`)**: Pure-K Ed25519 signing/verification, sticky revocation tombstones, per-key `alg` pinning, TTL freshness, and `specs/tla/JwksKeyRotation.tla`.
- **Cancel-Safe Async `Bulkhead` & Resilient Traced RPC (`kboot-mesh`)**: `Bulkhead` / `BulkheadPermit` (`specs/tla/AsyncBulkheadIsolation.tla`), `mesh_call_with_traceparent`, `mesh_call_resilient_async`, borrow-free `otlp_export_call_async`, and multi-alg `jwks_remote_apply_json` / `jwks_remote_verify_multi`.
- **Typed Config, W3C Trace Context, `SpanGuard` & Actuator Probes (`kboot-config` / `kboot`)**: `@ConfigProps` / `@ConfigKey` / `@ConfigRequired`, W3C `traceparent` automatic route propagation, RAII `SpanGuard`, compile-time `@HealthCheck` aggregation in `GET /ready`, and zero-boilerplate in-memory `TestApp`.
- **OWASP #1 Pure-K RFC 9106 Argon2id & Zero-Downtime Delegating Verifier (`kboot-auth`)**: `password_hash_argon2id` (default OWASP `m=19456, t=2, p=1`), `password_verify_argon2id`, `password_verify_auto` (`$argon2*` + legacy `pbkdf2_sha256$`), and `password_needs_rehash`.
- **Pure-K RFC 1952 HTTP Gzip Compression (`kboot-http` / `kboot`)**: Automatic `Accept-Encoding: gzip` negotiation (honoring `gzip;q=0`), `Content-Encoding: gzip` + `Vary: Accept-Encoding`, never-inflate guard, `KBOOT_GZIP_ENABLED` toggle, and 16 MiB zip-bomb capped `gzip_decompress_safe`.
- **Declarative Async-First Lifecycle Hooks (`kboot-config` / `kboot`)**: `@OnStart` / `@OnStartSync` (fail-fast before listener open) and `@OnShutdown` / `@OnShutdownSync` (strictly after in-flight drain), formally verified by `specs/tla/GracefulLifecycle.tla`.
- **Async PostgreSQL Extended Query & Cancel-Safe `PgAsyncTxGuard` (`kboot-orm`)**: `pg_params_push` + `pg_exec_params_async` / `pg_tls_exec_params_async` (arbitrary-length SQL-injection-proof `Parse`+`Bind`+`Execute`+`Sync`) and `PgAsyncTxGuard` (`using var tx = await pg_async_tx_begin(...)` with auto-rollback on cancel/drop and dirty-socket pool eviction, verified by `specs/tla/PgAsyncTxGuard.tla`).
- **Pure-K RFC 6238 TOTP MFA & Single-Use Recovery Codes (`kboot-auth`)**: `totp_generate_secret`, `totp_provisioning_uri`, `totp_code`, monotonic step-fenced `totp_verify_fenced` (eliminates same-window replay, verified by `specs/tla/TotpReplayGuard.tla`), and SHA-256 `recovery_codes_generate` / `recovery_code_consume`.
- **Async Streaming SSE & Chunked Transfer-Encoding (`kboot-http`)**: `AsyncSseStream` (`sse_begin_async` / `sse_send_async` / `sse_keepalive_async`), `AsyncChunkedStream` (`chunked_begin_async` / `chunked_write_async` / `chunked_end_async` with RAII `0\r\n\r\n` auto-termination), and real `net::peer_addr` peer IP extraction (eliminating the last `shortcut:` debt in `packages/`).
- **Deterministic Feature Flags & Kill-Switch (`kboot-config`)**: `FeatureFlagSet` (`flag_set`, `flag_kill`, `flag_is_enabled`, FNV-1a 0..99 `flag_rollout_bucket`, allowlists, and `flag_load_from_config` via `FLAG_*`).
- **RFC 9457 `application/problem+json` & HTTP Content Negotiation (`kboot-http`)**: `resp_problem`, `resp_problem_domain_error`, `req_accepts_media` (`;q=0` aware), and `req_prefers_json`.
- **Cancel-Safe `TokenBucket` Rate Limiter & Full-Jitter `RetryPolicy` (`kboot-mesh`)**: `token_bucket_open` / `token_bucket_try_take` / `token_bucket_acquire_async` (formally verified by `specs/tla/TokenBucketLimiter.tla`) and AWS-style full-jitter exponential backoff `retry_delay_jitter_ms`.
- **Bounded Concurrent `@Job` Worker Pool & Graceful Drain (`kboot-queue`)**: `WorkerPoolControl`, `run_worker_pool` (`task_scope()` bounded spawn + `join_all()`), and borrow-free `run_worker_pool_async` (formally verified by `specs/tla/AsyncWorkerPoolDrain.tla`).
- **Compile-Time Zero-Reflection `@Injectable` DI & Built-In Business AOP (`kboot-config` / `kboot`)**: `@Injectable("singleton"|"scoped"|"transient")`, `@Inject(token)`, `@Provide` / `@ProvideSync`, `@Override` test mock precedence, `di_wire` / `di_resolve` / `di_resolve_sync` with active-stack cycle detection (`DI_ERR_CYCLE`, verified by `specs/tla/DiGraphResolution.tla`), `di_describe_graph_json` manifest introspection, plus `@Timed` / `@TimedSync` and `@AuditLog` / `@AuditLogSync` `wrap` AOP decorators (all exported bare in `import kboot.prelude;`).
- **Enterprise Assurance & Production Kit**: 34 TLA+ formal specs (Base + Large verified), zero compiler warnings across all 13 packages, adversarial protocol fuzzing suite (`make test-fuzz`), sustained Keep-Alive/Gzip/SSE/Chunked/in-flight drain soak (`make test-soak`), industry naming enforcement in `kboot audit` + `AGENTS.md`, `SECURITY.md`, production `deploy/` templates, and local KAct CI (`.github/workflows/ci.yml` + `make ci-kact`).

### Fixed
- Cooperative `task_scope()` driving in `kboot::serve_concurrent_loop` (`scope.step()` / `scope.wait_for(1)`) so accepted peer tasks execute immediately under live multi-worker traffic.
- Sticky revocation tombstone preservation in `jwks_load_json` / `jwks_refresh_json` preventing stale JWKS snapshots from resurrecting revoked keys.
- `kboot make:*` and `kboot new` scaffolding generators normalized to strict `dotted.snake_case` logical IDs, `snake_case` functions/namespaces, and `PascalCase` structs.

## [1.1.0] - 2026-12-19
- Full 13-subpackage Pure-K framework, 5-process `kpm` concurrency race test suite, `kboot dev` multi-service hot-reload supervisor & Round-Robin proxy, and 160+ page bilingual documentation portal.
