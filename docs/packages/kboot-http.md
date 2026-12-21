# `kboot-http`: Async-First Route Decorators (`@Get` / `@GetSync`), `Request`/`Response` & OpenAPI

> **Package**: `packages/kboot-http/kboot_http.k` (100% Pure K)  
> **Role**: Async-First zero-reflection compile-time HTTP routing (`@Get`..`@Route` on `async fn`, explicit `*Sync` escape hatches `@GetSync`..`@RouteSync` on `fn`), `await`-safe `using`-disposable `Request`/`Response`, lock-free `ThrottleLimiter`, RFC 8446 TLS 1.3 + mTLS, and OpenAPI 3.1.0.

## 1. Async-First Decorators & `*Sync` Escape Hatches

All primary decorators target `async fn` by default. Explicit synchronous escape hatches use the `*Sync` suffix (`on fn`):

| Async-First (`on async fn`) | Sync Escape Hatch (`on fn`) | Effect |
| :--- | :--- | :--- |
| `@Get` / `@Post` / `@Put` / `@Patch` / `@Delete` / `@Route` | `@GetSync` / `@PostSync` / `@PutSync` / `@PatchSync` / `@DeleteSync` / `@RouteSync` | Binds route in `kboot_routes::*` with `{param}` and `*` wildcard support |
| `@AuthGuard` | — | Declares compile-time async auth guard in `kboot_middleware::*` (fails closed 401 if omitted) |
| `@Middleware` / `@UseMiddleware` | `@MiddlewareSync` / `@UseMiddlewareSync` | Declares & attaches named middlewares in `kboot_middleware::*` |
| `@RequireAuth` / `@RequireRole` | `@RequireAuthSync` / `@RequireRoleSync` | Enforces `@AuthGuard` (or `CheckAuth` in sync mode) before handler execution |
| `@Throttle` | `@ThrottleSync` | Lock-free sliding-window rate limit (`429` + `Retry-After`) |
| `@CacheControl` / `@Deprecated` / `@OpenApi` | `@CacheControlSync` / `@DeprecatedSync` / `@OpenApiSync` | Injects response headers and populates `/openapi.json` (both async & sync routes) |

## 2. Async-First `Request` & `Response` (`using`-Disposable) Fluent Reference

`Request` and `Response` are fixed-layout (`AK_FIXED`), `await`-safe, `using`-disposable structs (fast inline buffers + automatic heap overflow freed by `dispose()`); `RequestSync` and `ResponseSync` are the synchronous `root struct` counterparts for `@GetSync` / reactor loops:

| Target | Methods / Functions | Behavior |
| :--- | :--- | :--- |
| **`Request`** | `req.header(k)`, `req.bearer_token()`, `req.param(k)`, `req.query_str(k)`, `req.query_int(k, def)`, `req_body_copy(req, out&)` | Case-insensitive header lookup, up to 8 named path params, query & overflow-safe body |
| **`Response`** | `resp.json(st, s)`, `resp.json_struct(st, v)`, `resp.text(st, s)`, `resp.html(st, h)`, `resp.empty(st)`, `resp.header(k, v)`, `resp.error(err)` | Fluent response writers with automatic CRLF header-injection stripping |
| **Binding & Guards** | `bind_json`, `bind_and_validate`, `bind_query`, `bind_form_and_validate`, `throttle_limiter_new()`, `metrics_handle_new()` | One-call JSON/Form validation (`400`/`422`) + lock-free `using`-disposable rate limiter & metrics |
| **Sync Counterparts** | `RequestSync`, `ResponseSync`, `dispatch_routes_sync`, `dispatch_routes_guarded_sync`, `serve_static_file`, `resp_json_etag` | Zero-copy sync reactor & high-throughput pipeline helpers |

- Specificity matching always tries static literal routes before `{param}` and wildcard routes, and `normalize_request_path` blocks `..` traversal before dispatch.
- Next: [512-Peer Keep-Alive Reactor](kboot-http-reactor.html) · [Middleware, CORS & OpenAPI](kboot-http-middleware.html)
