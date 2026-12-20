# `kboot-http`: 14 Route Decorators, Prefix8 Routing & Request/Response API

> **Package**: `packages/kboot-http/kboot_http.k` (4,119 LOC, 100% Pure K)  
> **Role**: Zero-reflection compile-time HTTP routing (80.1M ops/s 20-route dispatch), specificity-ordered matching, fluent `Request`/`Response` builders, multipart uploads, static file serving, and ETag conditional caching.

## 1. The 14 Compile-Time HTTP Decorators

| Decorator | Signature | Effect |
| :--- | :--- | :--- |
| `@Get` / `@Post` / `@Put` / `@Patch` / `@Delete` / `@Route` | `@Get("/v1/orders/{id}")` | Binds route in `kboot_routes::*` with `{param}` and `*` support |
| `@Middleware` / `@UseMiddleware` | `@UseMiddleware("audit")` | Declares & attaches named middlewares in `kboot_middlewares::*` |
| `@RequireAuth` / `@RequireRole` | `@RequireRole("operator")` | Enforces `CheckAuth` guard before handler execution |
| `@Throttle` | `@Throttle(60, 60000)` | Thread-safe sliding-window rate limit (`429` + `Retry-After`) |
| `@CacheControl` / `@Deprecated` / `@OpenApi` | `@OpenApi("Create order", "Orders")` | Injects response headers and populates `/openapi.json` |

## 2. `Request` & `Response` (`root struct`) Fluent Reference

| Target | Methods / Functions | Behavior |
| :--- | :--- | :--- |
| **`Request`** | `req.header(k)`, `req.header_last(k)`, `req.bearer()`, `req.cookie(k)`, `req.param(k)`, `req.query_param(k, out&)`, `req.query_int(k, def)` | Case-insensitive header lookup, decoded path & query params |
| **`Response`** | `resp.json(st, s)`, `resp.json_struct(st, v)`, `resp.text(st, s)`, `resp.html(st, h)`, `resp.bytes(st, ct, d)`, `resp.empty(st)`, `resp.redirect(st, loc)`, `resp.error(err)` | Fluent response writers with automatic CRLF header-injection stripping |
| **Headers & Caching** | `resp.header(k, v)`, `resp.vary(tok)`, `resp.cookie(...)`, `resp.security_headers()`, `resp_json_etag(req, resp, st, body)` | Safe cookie escaping, `304 Not Modified` ETag matching |
| **Binding & Files** | `bind_json`, `bind_and_validate`, `bind_query`, `bind_form_and_validate`, `parse_multipart`, `serve_static_file` | One-call JSON/Form validation (`400`/`422`) and traversal-safe static serving |

- Specificity matching always tries static literal routes before `{param}` routes, and `normalize_request_path` blocks `..` traversal before dispatch.
- Next: [512-Peer Keep-Alive Reactor](kboot-http-reactor.html) · [Middleware, CORS & OpenAPI](kboot-http-middleware.html)
