# `kboot-http`: `@Throttle` Rate Limiter, Named Middleware, CORS & OpenAPI 3.1

> **Source**: `packages/kboot-http/kboot_http.k` (L2084–L2135, L2845–L3010, L3637–L4119)  
> **Role**: Thread-safe sliding-window rate limiting (`RateLimiter`), compile-time middleware chains (`@Middleware` / `@UseMiddleware`), strict CORS allowlists, security headers, and zero-YAML OpenAPI 3.1.0 generation.

## 1. Rate Limiting & Middleware Reference

| API | Signature / Usage | Behavior |
| :--- | :--- | :--- |
| `@Throttle(max, window_ms)` | Route decorator | Automatically rate-limits `<client_ip>:<route>`, returns `429` + `Retry-After` |
| `rl.allow(key, max, win_ms, now_ms)` | `allow(rl&, key, max, win, now) -> remaining, bool` | Custom tenant/API-key rate limiting with spinlock + automatic bucket eviction |
| `@Middleware("name")` / `@UseMiddleware("name")` | Functions in `kboot_middlewares::*` | Return `true` to continue or `false` after writing an early response |
| `resp.cors(origin, allow_origins)` | Exact origin matching | Echoes matched origin + appends `Vary: Origin` |
| `resp.security_headers()` | Default hardening | Sets `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy` |
| `format_access_log_json` | `format_access_log_json(req, resp, lat_us, out&)` | Structured JSON access log line with `trace_id` |
| `openapi_json` / `routes_manifest_json` | `openapi_json(title, version, out&)` | Compile-time OpenAPI 3.1.0 spec served at `/openapi.json` |

## 2. Named Middleware Example

```k
@Middleware("require_tenant")
fn kboot_middlewares::require_tenant(ctx: AppCtx&, req: Request&, resp: Response&) -> bool {
    let _ = ctx;
    if req.header("X-Tenant-Id").len == 0 {
        let _ = resp.error(kboot_ddd::err_validation("X-Tenant-Id", "required"));
        return false;
    }
    return true;
}
```

- Previous: [512-Peer Reactor](kboot-http-reactor.html) · Textbook: [Chapter 2](../tutorial/ch02-http-validation.html)
