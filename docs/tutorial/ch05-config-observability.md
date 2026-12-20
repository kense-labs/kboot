# Chapter 5: Config Audits, Secret-Redacted Logs, Tracing & Prometheus Metrics

> **Goals**: Build 12-Factor observability with `kboot-config` — fail-fast `ConfigReport` startup checks, automatic 8-pattern `redact_secrets` structured logging, `@Traced` / `@TracedAsync` compile-time spans, and Prometheus `/metrics` with `LatencyHistogram`.

## 5.1 Fail-Fast `ConfigReport` Startup Auditing

```k
var cfg = Config { .. };
let _ = cfg.load_dotenv_file(".env", false); // OS env overrides .env

var report = ConfigReport { .. };
var jwt_secret: u8[>..] = [];
var db_url: u8[>..] = [];
let _ = cfg.require("JWT_SECRET", report, jwt_secret);
let _ = cfg.require("DATABASE_URL", report, db_url);

if !report.ok() {
    var msg: u8[>..] = [];
    report.format_missing(msg);
    write_stderr(msg[..]); // Reports EVERY missing key in one shot
    exit(1);
}
```

## 5.2 Structured `Logger` & 8-Pattern Automatic Secret Redaction

`Logger` calls `kboot_config::redact_secrets` before formatting every line, masking:
1. `Bearer <token>` (including URL-encoded `%20`/`%09`/`+` and JSON-escaped quotes)
2. `Basic <credentials>`
3. `sk-...` (Stripe / OpenAI keys)
4. `ksac_...` / `ks_...` / `oa_...` (Kense & OAuth tokens)
5. `ghp_...` (GitHub PATs)
6. `eyJ...` (raw Base64url JWTs >= 20 chars)

```k
let logger = Logger {
    component: "billing_api",
    min_level: kboot_config::LOG_INFO,
    json_format: true,
};
logger.info("retry failed header=Bearer eyJhbGciOiJIUzI1NiJ9.aaa.bbb key=sk-live_999", req.trace_id[..]);
```

Plain-text mode also runs `append_log_plain_sanitized` to strip CR/LF control bytes and prevent log forging.

## 5.3 Compile-Time AOP Tracing & Prometheus Metrics

```k
@Traced("billing.calculate_invoice")
fn calculate_invoice(amount_cents: i64, tax_bps: i64) -> i64 {
    return amount_cents + (amount_cents * tax_bps) / 10000;
}

var metrics = Metrics { .. };
var http_lat = kboot_config::LatencyHistogram { .. };
let _ = metrics.inc("orders_created_total", 1).set("active_conns", 4);
let _ = http_lat.observe_us(380).observe_us(1450);

var prom: u8[>..] = [];
metrics.render_prometheus(prom);
http_lat.render_prometheus("orders_handler_duration_us", prom);
```

## 5.4 Exercises

1. Add a required `ADMIN_EMAIL` key to `examples/saas_console/main.k` and verify `ConfigReport::format_missing` lists it on boot.
2. Unit-test `kboot_config::redact_secrets` against `Bearer%20eyJhbGciOiJIUzI1NiJ9.payload.sig` and `ghp_secret12345`.

- Previous: [Chapter 4 · ORM & Transactions](ch04-orm-transactions.html)
- Next: [Chapter 6 · Realtime & Inertia v2](ch06-realtime-inertia.html)
- Reference: [kboot-config](../packages/kboot-config.html) · [Logs & Tracing](../packages/kboot-config-observability.html) · [Prometheus Metrics](../packages/kboot-config-metrics.html)
