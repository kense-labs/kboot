# `kboot-config`: Secret-Redacted Logging & Compile-Time `@Traced` Spans

> **Source**: `packages/kboot-config/kboot_config.k` (L306–L512, L708–L758)  
> **Role**: Single-pass ReDoS-free secret scrubbing (`redact_secrets`), CRLF-safe structured `Logger`, and compile-time AOP tracing via `@Traced` / `@TracedSync`.

## 1. The 8 Secret Patterns Scrubbed Automatically by `redact_secrets`

| Pattern | Example Masked Output | Evasion Hardening |
| :--- | :--- | :--- |
| `Bearer <token>` | `Bearer [REDACTED]` | Handles URL-encoded `%20`/`%09`/`+` & JSON-escaped `\"tok\"` |
| `Basic <token>` | `Basic [REDACTED]` | Handles URL-encoded & quoted credentials |
| `sk-...` | `[REDACTED]` | Word-boundary checked (Stripe / OpenAI keys) |
| `ksac_...` / `ks_...` / `oa_...` | `[REDACTED]` | Kense service accounts & OAuth tokens |
| `ghp_...` | `[REDACTED]` | GitHub Personal Access Tokens |
| `eyJ...` (>= 20 bytes) | `[REDACTED]` | Raw Base64url JWTs even without `Bearer` prefix |

## 2. `Logger` Struct & AOP Tracing Reference

```k
struct Logger {
    component: u8[..63] = "kboot", // Note: field is `component`, not `service`
    min_level: i32 = 20,          // LOG_DEBUG(10) / LOG_INFO(20) / LOG_WARN(30) / LOG_ERROR(40)
    json_format: bool = true,     // JSON Lines vs sanitized single-line plain text
}
```

| API | Signature | Purpose |
| :--- | :--- | :--- |
| `redact_secrets` | `redact_secrets(input, out&)` | Scrub secrets from any arbitrary text |
| `log_format` / `log_emit` | `log_format(logger, level, msg, trace_id, out&)` | Format/emit redacted, CRLF-sanitized log line |
| `logger.debug` / `.info` / `.warn` / `.error` | `info(logger, msg, trace_id = "")` | Level helpers |
| `@Traced` / `@TracedSync` | `@Traced("billing.compute_tax")` | Compile-time function duration wrapper |
| `SpanGuard` (`using`) | `using var sp = span_start(svc, name, tc)` + `span_finish_into(sp, batch)` | RAII OTLP span recorder (`dispose()` seals `end_ns` even on early return or cancel) |
| `@HealthCheck` / `@HealthCheckSync` | `@HealthCheck("upstream") async fn kboot_health::...` | Compile-time Actuator readiness probe auto-aggregated into `/ready` (`200` / `503`) |
| `trace_set_logging_enabled` / `trace_get_call_count` / `trace_get_last_duration_us` | Atomic span telemetry controls | Query or log AOP spans without locks |

## 3. Verification Test

```k
var safe: u8[>..] = [];
kboot_config::redact_secrets("Authorization: Bearer%20eyJhbGciOiJIUzI1NiJ9.aaa.bbb key=sk-live_42 ghp_tok99", safe);
assert(find(safe, "sk-live_42") < 0 && find(safe, "ghp_tok99") < 0 && find(safe, "[REDACTED]") >= 0);
```

- Previous: [Config & .env](kboot-config.html) · Next: [Prometheus Metrics](kboot-config-metrics.html)
