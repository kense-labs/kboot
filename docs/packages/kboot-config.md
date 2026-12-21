# `kboot-config`: Open-Addressed Config, `.env` Loading & Fail-Fast Audits

> **Package**: `packages/kboot-config/kboot_config.k` (829 LOC, 100% Pure K)  
> **Role**: Provides open-addressed `Config`, full `.env` parsing, and fail-fast `ConfigReport` startup validation.

## 1. Config & Audit API Reference

Both `Config` and `ConfigReport` are `root struct`s — declare them in `main()` or test locals and pass by `&`:

| Function / Fluent Method | Signature | Behavior |
| :--- | :--- | :--- |
| `config_set` / `cfg.set` | `set(cfg, key, value) -> Config&` | Insert or update key (auto-compacts arena on overwrites) |
| `config_load_dotenv_str` / `cfg.load_dotenv` | `load_dotenv(cfg, content, override = false) -> Config&` | Parses `#` comments, quotes, escapes, and `export KEY=VAL` |
| `config_load_dotenv_file` / `cfg.load_dotenv_file` | `load_dotenv_file(cfg, path, override = false) -> bool` | Loads `.env` from disk; returns `false` cleanly if absent |
| `config_get` / `cfg.get` | `get(cfg, key, default_val, out&)` | **Env-first**: `os::getenv` -> local `cfg` -> `default_val` |
| `config_get_override_first` / `cfg.get_override_first` | `get_override_first(cfg, key, default_val, out&)` | **Local-first**: ideal for deterministic unit tests |
| `config_get_int` / `cfg.get_int` | `get_int(cfg, key, default_val) -> i64` | Typed integer lookup with fallback |
| `config_get_bool` / `cfg.get_bool` | `get_bool(cfg, key, default_val) -> bool` | Parses `1/true/yes/on` vs `0/false/no/off` |
| `config_require` / `cfg.require` | `require(cfg, key, report&, out&) -> bool` | Records missing/empty keys into `report` |
| `config_report_ok` / `report.ok` | `ok(report) -> bool` | True iff zero required keys are missing |
| `config_report_format` / `report.format_missing` | `format_missing(report, out&)` | Formats all missing keys in one startup diagnostic |
| `@ConfigProps` / `@ConfigKey` / `@ConfigRequired` + `cfg.bind_props` | `config_bind_props<T>(cfg, report&, out&) -> bool` | Zero-reflection compile-time typed config struct binding (Spring `@ConfigurationProperties` equivalent) |
| `config_active_profile` / `config_is_profile` | `config_is_profile(cfg, "prod") -> bool` | Resolves active profile (`KBOOT_PROFILE` -> `APP_ENV` -> `"dev"`) |
| `w3c_parse_traceparent` / `w3c_format_traceparent` / `w3c_child_context` | W3C Trace Context Level 1 (`checkfree fn`) | Strict 55-byte `00-<32hex>-<16hex>-<2hex>` parser & child span propagation (wired automatically into `kboot-http`) |
| `FeatureFlagSet` (`flag_set` / `flag_kill` / `flag_is_enabled` / `flag_rollout_bucket` / `flag_load_from_config`) | `flag_is_enabled(flags, "billing.v2", subject_id) -> bool` | Pure-K deterministic progressive rollout (FNV-1a 0..99 bucketing), tenant allowlists, emergency kill-switch, and `FLAG_*` env loading |
| `@Injectable` / `@Inject` / `@Provide` / `@ProvideSync` / `@Override` + `di_wire` / `di_resolve` | `let svc, ok = await di_wire<kboot_services::OrderService>(cfg);` | Compile-time zero-reflection DI graph wiring with active-stack cycle detection (`DI_ERR_CYCLE`), `@Override` mock precedence & JSON introspection (`DiGraphResolution.tla`) |
| `@Timed` / `@TimedSync` & `@AuditLog` / `@AuditLogSync` | `wrap { await next() }` compile-time AOP aspects | Zero-overhead latency & audit aspects (`aop_timed_count`, `aop_timed_last_ns`, `aop_audit_count`) |

## 2. Fail-Fast Startup Pattern

```k
var cfg = Config { .. };
let _ = cfg.load_dotenv_file(".env", false);
var report = ConfigReport { .. };
var db_url: u8[>..] = [];
var jwt_key: u8[>..] = [];
let _ = cfg.require("DATABASE_URL", report, db_url);
let _ = cfg.require("JWT_SECRET", report, jwt_key);
if !report.ok() {
    var msg: u8[>..] = [];
    report.format_missing(msg);
    write_stderr(msg[..]);
    exit(1);
}
```

- Next: [Redacted Logs & Tracing](kboot-config-observability.html) · [Prometheus Metrics](kboot-config-metrics.html)
- Textbook: [Chapter 5 · Config & Observability](../tutorial/ch05-config-observability.html)
