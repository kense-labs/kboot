# `kboot-http`：14 个路由治理装饰器、Prefix8 静态路由与请求/响应 API

> **所属子包**：`packages/kboot-http/kboot_http.k`（4,119 行，100% Pure K）  
> **核心职责**：提供编译期零反射 HTTP 路由发现、Prefix8 前缀路由表（20 路由匹配 **80.1M ops/s**）、流畅的 `Request`/`Response` API、Multipart 表单上传、防路径穿越静态文件服务与 OpenAPI 3.1.0 自动生成。

## 1. 14 个编译期 HTTP 装饰器一览

通过 `import kboot.prelude;` 全部无前缀可用，作用于 `kboot_routes::*`（路由）与 `kboot_middlewares::*`（命名中间件）：

| 装饰器 | 签名 | 作用 |
| :--- | :--- | :--- |
| `@Get` / `@Post` / `@Put` / `@Patch` / `@Delete` | `@Get("/v1/orders/{id}")` | 绑定标准 HTTP 方法与路径模板（支持 `{param}` 与 `*` 通配） |
| `@Route` | `@Route("OPTIONS", "/v1/*")` | 绑定自定义 HTTP 方法与路径 |
| `@Middleware` | `@Middleware("audit_log")` | 注册命名中间件处理器（位于 `kboot_middlewares::*`） |
| `@UseMiddleware` | `@UseMiddleware("audit_log")` | 为路由挂载一个或多个前置命名中间件 |
| `@RequireAuth` | `@RequireAuth` | 强制执行 `CheckAuth` 认证守卫（角色为空串） |
| `@RequireRole` | `@RequireRole("operator")` | 强制执行认证 + 最低角色校验 |
| `@Throttle` | `@Throttle(60, 60000)` | 按客户端 IP + 路由名执行每窗口最大请求数限流（超限返回 `429`） |
| `@CacheControl` | `@CacheControl("private, max-age=5")` | 自动向成功响应注入 `Cache-Control` 响应头 |
| `@Deprecated` | `@Deprecated("Use /v2/orders")` | 自动注入 `Deprecation: true` 与 `X-Deprecated-Reason` 头 |
| `@OpenApi` | `@OpenApi("Create order", "Orders")` | 为 `/openapi.json` 生成摘要与 Tag 分组 |

## 2. `Request` 与 `Response`（均为 `root struct`）流畅 API

| 对象 | 常用方法 / 函数 | 说明 |
| :--- | :--- | :--- |
| **`Request`** | `req.header(name)` / `req.header_last(name)` | 大小写不敏感读取首个/末尾 HTTP 请求头 |
| **`Request`** | `req.bearer()` / `req.cookie(name)` | 提取 `Authorization: Bearer <tok>` 或指定 Cookie 值 |
| **`Request`** | `req.param(name)` / `req.query_param(name, out)` / `req.query_int(name, def)` | 读取路径参数与已 URL 解码的查询参数 |
| **`Response`** | `resp.json(status, body)` / `resp.json_struct(status, val)` | 写入 `application/json` 响应（`json_struct` 零反射序列化） |
| **`Response`** | `resp.text(status, s)` / `resp.html(status, h)` / `resp.bytes(status, ct, data)` / `resp.empty(status)` | 写入文本、HTML、二进制或空响应 |
| **`Response`** | `resp.header(k, v)` / `resp.vary(tok)` / `resp.cookie(...)` / `resp.security_headers()` | 链式设置头、去重 `Vary`、防注入 Cookie 与安全响应头 |
| **`Response`** | `resp.error(domain_err)` / `resp.redirect(status, loc)` / `resp.method_not_allowed(allow_csv)` | 自动将 `DomainError` 映射为精确 HTTP 状态码与 JSON |
| **绑定助手** | `bind_json` / `bind_and_validate` / `bind_query` / `bind_form` / `bind_form_and_validate` | 一步解码 JSON / Query / Form 并返回 400 或 422 校验 JSON |
| **文件与表单** | `parse_multipart` / `multipart_find_field` / `multipart_part_data` / `serve_static_file` | 解析 Multipart 上传与防 `..` 路径穿越的静态文件托管 |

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
@OpenApi("Fetch single order with ETag support", "Orders")
fn kboot_routes::get_order(ctx: AppCtx&, req: Request&, resp: Response&) {
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, req.param("id"), row);
    if !err.is_ok() { let _ = resp.error(err); return; }
    if !found { let _ = resp.error(kboot_ddd::err_not_found("order", req.param("id"))); return; }
    // 自动计算弱/强 ETag：若客户端 If-None-Match 命中则直接返回 304 Not Modified！
    kboot_http::resp_json_etag(req, resp, 200, row[..]);
}
```

- 下一篇：[kboot-http · 512 并发 Keep-Alive Reactor 与内置客户端](kboot-http-reactor.html) · [kboot-http · 限流、CORS 与 OpenAPI 3.1](kboot-http-middleware.html)
- 教材配套：[第 2 章 · HTTP 路由、鉴权与 128B LUT 校验](../tutorial/ch02-http-validation.html)
