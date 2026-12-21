# `kboot-http`：`@Throttle` 限流、命名中间件、CORS 安全与 OpenAPI 3.1.0

> **源码位置**：`packages/kboot-http/kboot_http.k`（L2084–L2135, L2845–L3010, L3637–L4119）  
> **核心职责**：提供线程安全滑动窗口限流器 `RateLimiter`、编译期命名中间件链、符合安全最佳实践的 CORS 策略与安全响应头，以及零手写 YAML 的 OpenAPI 3.1.0 规范生成器。

## 1. 线程安全 `RateLimiter`（`root struct`）与 `@Throttle`

`RateLimiter` 采用开放寻址哈希表 + 自旋锁（`rl_lock_acquire`）与自动过期桶回收（`rl_evict_expired`），在多线程 Reactor 下并发安全且内存有界：

| 用法 | 签名 / 注解 | 说明 |
| :--- | :--- | :--- |
| **声明式限流** | `@Throttle(60, 60000)` | 自动按 `<client_ip>:<route_name>` 限流：每 60 秒最多 60 次；超限自动返回 `429 Too Many Requests` 并附带 `Retry-After` 头与递增 `Metrics` 计数 |
| **手动限流** | `rl.allow(key, max_req, window_ms, now_ms) -> remaining, allowed` | 自定义按租户 ID、API Key 或业务资源限流（如 `tenant:acme:export`） |

```k
var rl = RateLimiter { .. };
let rem, ok = rl.allow("tenant:acme:export", 5, 60000, kboot_ddd::now_ms());
if !ok {
    let _ = resp.error(kboot_ddd::err_rate_limited("export quota exceeded"));
    return;
}
```

## 2. 编译期命名中间件（`@Middleware` + `@UseMiddleware`）

中间件函数定义在 `kboot_middlewares` 命名空间中，返回 `bool`（`true` 继续后续链条；`false` 表示中间件已写入响应并短路）：

```k
@Middleware("require_tenant_header")
fn kboot_middlewares::require_tenant_header(ctx: AppCtx&, req: Request&, resp: Response&) -> bool {
    let _ = ctx;
    if req.header("X-Tenant-Id").len == 0 {
        let _ = resp.error(kboot_ddd::err_validation("X-Tenant-Id", "missing tenant header"));
        return false;
    }
    return true;
}

@Get("/v1/reports")
@UseMiddleware("require_tenant_header")
@RequireAuth
async fn kboot_routes::list_reports(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let _ = ctx; let _ = req;
    let _ = resp.json(200, "[]");
}
```

## 3. CORS 白名单、安全响应头与结构化访问日志

| 函数 / 方法 | 说明 |
| :--- | :--- |
| `resp_apply_cors` / `resp.cors(origin, allow_origins)` | 仅对精确匹配白名单的 `Origin` 回显 `Access-Control-Allow-Origin` 并自动附加 `Vary: Origin`（防 CDN 缓存污染）；禁止把 `*` 与凭证混用 |
| `resp_security_headers` / `resp.security_headers()` | 一键注入 `X-Content-Type-Options: nosniff`、`X-Frame-Options: DENY`、`Referrer-Policy: no-referrer` 等默认防护头 |
| `format_access_log_json(req, resp, latency_us, out)` | 生成含 `method`、`path`、`status`、`latency_us`、`trace_id` 的单行 JSON 访问日志 |

## 4. 编译期自动生成 OpenAPI 3.1.0 与路由清单

无需手写或同步维护外部 `openapi.yaml`：`kboot_http::openapi_json(title, version, out)` 在编译期遍历所有 `kboot_routes::*`，自动提取 HTTP 方法、路径参数 `{id}`、`@OpenApi(summary, tag)`、`@Deprecated` 与鉴权标注，输出完整 OpenAPI 3.1.0 JSON 文档（默认挂载于 `GET /openapi.json`，路由摘要挂载于 `GET /routes`）。

- 上一篇：[kboot-http · 512 并发 Keep-Alive Reactor](kboot-http-reactor.html)
- 教材配套：[第 2 章 · HTTP 路由、鉴权与 128B LUT 校验](../tutorial/ch02-http-validation.html)
