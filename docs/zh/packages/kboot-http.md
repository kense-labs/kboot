# `kboot-http`：异步优先路由装饰器（`@Get` / `@GetSync`）、`Request`/`Response` 与 OpenAPI

> **所属子包**：`packages/kboot-http/kboot_http.k`（100% Pure K）  
> **核心职责**：提供异步优先（Async-First）编译期零反射 HTTP 路由发现（默认 `@Get`..`@Route` 面向 `async fn`，同步逃生口统一以 `*Sync` 结尾如 `@GetSync`）、可跨 `await` 借用且支持 `using` 释放的 `Request`/`Response`、无锁限流器 `ThrottleLimiter`、纯 K RFC 8446 TLS 1.3 + mTLS 与 OpenAPI 3.1.0 自动生成。

## 1. 异步优先编译期 HTTP 装饰器与 `*Sync` 同步逃生口

通过 `import kboot.prelude;` 全部无前缀可用，作用于 `kboot_routes::*`（路由）与 `kboot_middleware::*`（认证守卫与命名中间件）：

| 异步优先默认（`on async fn`） | 同步逃生口（`on fn`） | 作用 |
| :--- | :--- | :--- |
| `@Get` / `@Post` / `@Put` / `@Patch` / `@Delete` / `@Route` | `@GetSync` / `@PostSync` / `@PutSync` / `@PatchSync` / `@DeleteSync` / `@RouteSync` | 绑定标准/自定义 HTTP 路由（支持 `{param}` 与 `*` 通配） |
| `@AuthGuard` | — | 在 `kboot_middleware::*` 声明异步认证守卫（未声明时 fail-closed 返回 401） |
| `@Middleware` / `@UseMiddleware` | `@MiddlewareSync` / `@UseMiddlewareSync` | 注册并按名挂载异步前置中间件 |
| `@RequireAuth` / `@RequireRole` | `@RequireAuthSync` / `@RequireRoleSync` | 强制执行 `@AuthGuard` 认证与最低角色校验 |
| `@Throttle` | `@ThrottleSync` | 按客户端 IP + 路由名执行无锁原子滑动窗口限流（超限返回 `429` + `Retry-After`） |
| `@CacheControl` / `@Deprecated` / `@OpenApi` | `@CacheControlSync` / `@DeprecatedSync` / `@OpenApiSync` | 注入响应头并同时汇总异步与同步路由至 `/openapi.json` |

## 2. 异步优先 `Request` 与 `Response`（`using` 确定性释放）流畅 API

`Request` 与 `Response` 采用定长（`AK_FIXED`）内联快路径 + 大负载堆溢出（`dispose()` 自动释放），支持直接跨 `await` 借用；同步 Reactor 与 `@GetSync` 对应使用 `RequestSync` / `ResponseSync`：

| 对象 | 常用方法 / 函数 | 说明 |
| :--- | :--- | :--- |
| **`Request`** | `req.header(name)` / `req.bearer_token()` | 大小写不敏感读取 HTTP 请求头及 `Bearer` 令牌 |
| **`Request`** | `req.param(name)` / `req.query_str(name)` / `req.query_int(name, def)` / `req_body_copy(req, out)` | 读取最多 8 个命名路径参数、查询参数与溢出安全的请求体 |
| **`Response`** | `resp.json(status, body)` / `resp.json_struct(status, val)` | 写入 `application/json` 响应（`json_struct` 零反射序列化） |
| **`Response`** | `resp.text(status, s)` / `resp.html(status, h)` / `resp.empty(status)` / `resp.header(k, v)` | 链式写入文本、HTML、空响应与防 CRLF 注入响应头 |
| **`Response`** | `resp.error(domain_err)` | 自动将 `DomainError` 映射为精确 HTTP 状态码与标准 JSON |
| **绑定与限流** | `bind_json` / `bind_and_validate` / `bind_query` / `bind_form_and_validate` / `throttle_limiter_new()` / `metrics_handle_new()` | 一步解码校验（400/422）+ `using` 管理的无锁原子限流与指标句柄 |
| **同步逃生口** | `RequestSync` / `ResponseSync` / `dispatch_routes_sync` / `dispatch_routes_guarded_sync` / `serve_static_file` / `resp_json_etag` | 用于 `@GetSync` 及同步零拷贝 Reactor 管线 |

## 3. 两阶段特异性匹配与规范化安全

`dispatch_routes_guarded` 自动执行两阶段路由匹配（`path_specificity`）：
1. **Pass 0（静态精确路径优先）**：如 `/v1/orders/summary` 永远优先于 `/v1/orders/{id}`，彻底避免路由声明顺序引发遮蔽 Bug。
2. **Pass 1（参数化路由）**：提取 `{id}` 等路径参数并自动做百分号解码（`clip_maybe_decode`）。
3. **路径穿越防护**：所有请求在匹配前经过 `normalize_request_path` 拒绝非法 `..` 越界访问；所有响应头经 `strip_ctl_header_chars` 彻底阻断 CRLF 响应拆分攻击。

## 4. 代码配方：条件 ETag 缓存与结构化绑定

```k
@Get("/v1/orders/{id}")
@RequireAuth
@CacheControl("private, max-age=10")
@OpenApi("Fetch single order", "Orders")
async fn kboot_routes::get_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    await yield_now();
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, req.param("id"), row);
    if !err.is_ok() { let _ = resp.error(err); return; }
    if !found { let _ = resp.error(kboot_ddd::err_not_found("order", req.param("id"))); return; }
    let _ = resp.json(200, row[..]);
}
```

- 下一篇：[kboot-http · 512 并发 Keep-Alive Reactor 与内置客户端](kboot-http-reactor.html) · [kboot-http · 限流、CORS 与 OpenAPI 3.1](kboot-http-middleware.html)
- 教材配套：[第 2 章 · HTTP 路由、鉴权与 128B LUT 校验](../tutorial/ch02-http-validation.html)
