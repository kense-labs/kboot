# 第 2 章：HTTP 路由、JWT 密钥轮换、RBAC 与 128B LUT 校验

> 本章目标：掌握 KBoot 完整的 Web 入口防护链——从 Prefix8 路由分发、`@RequireAuth` / `@RequireRole` + `JwtKeyRing` 零停机轮换、`Principal` + `ResourceAcl` 细粒度 ACL、到 `bind_and_validate` 的 422 校验、三态 `Patch<T>` 与 `@PublicUrl` SSRF 拦截。

## 2.1 请求进入 KBoot 后的精确执行管线

当 HTTP/1.1 Keep-Alive 请求抵达 `kboot::handle_app_request` 时，会按严格顺序通过 7 道关口：

1. **内置运维端点短路**：`kboot::handle_builtin_endpoints` 优先处理 `/healthz`、`/readyz`、`/metrics`、`/openapi.json`、`/routes`。
2. **路径规范化与防穿越**：`kboot_http::normalize_request_path` 清理重复斜杠并拒绝非法 `..` 路径穿越。
3. **两阶段特异性路由匹配**：静态字面段路由优先级严格高于 `{param}` 占位符路由（例如 `/v1/orders/export` 永远先于 `/v1/orders/{id}` 命中）。
4. **命名中间件链**：按 `@UseMiddleware("name")` 顺序调用 `kboot_middlewares::*`，任一返回 `false` 立即短路响应。
5. **鉴权与角色守卫**：检测到 `@RequireAuth` 或 `@RequireRole("operator")` 时，触发 `serve_app` / `handle_app_request` 传入的 `CheckAuth` 守卫回调。
6. **限流与缓存头**：`@Throttle(max_requests, window_ms)` 自动调用线程安全的 `RateLimiter`（超限返回 `429` + `Retry-After`）；`@CacheControl` 与 `@Deprecated` 自动注入响应头。
7. **DTO 绑定校验与业务执行**：`kboot_http::bind_and_validate` 一次完成 JSON 解码 + 13 个装饰器校验，失败直接返回标准 `422` JSON。

## 2.2 `JwtKeyRing` 零停机密钥轮换与严格校验

生产环境切忌把单一静态密钥写死在内存中——一旦轮换就会让全站已签发的 Token 瞬间失效。`kboot-auth` 提供 `root struct JwtKeyRing`，通过 JWT Header 中的 `kid` 字段实现多密钥平滑轮换与精确吊销：

```k
var g_keyring = JwtKeyRing { .. };

fn init_keys() {
    // 1. 轮换窗口期：同时注册旧密钥 k1 与新密钥 k2
    let _ = g_keyring
        .add("k1", "old-prod-secret-2026q1")
        .add("k2", "new-prod-secret-2026q2");
}

fn issue_token(user_id: const u8[:], role: const u8[:], tok_out: u8[>..]&) -> bool {
    var payload: u8[>..] = [];
    format(payload, "{\"sub\":\"", user_id, "\",\"role\":\"", role,
           "\",\"iss\":\"kboot-api\",\"aud\":\"billing\",\"exp\":",
           kboot_ddd::now_sec() + 3600, "}");
    // 新签发一律使用 k2
    return kboot_auth::jwt_sign_hs256_kid(payload[..], "k2", "new-prod-secret-2026q2", tok_out);
}

fn verify_bearer(req: const Request&, claims_out: u8[>..]&) -> bool {
    let tok = req.bearer();
    if tok.len == 0 { return false; }
    // 严格校验签名（ct_eq 常量时间）、exp、iss、aud 与 30 秒时钟偏移 leeway
    return g_keyring.verify_hs256(tok, kboot_ddd::now_sec(), "kboot-api", "billing", 30, claims_out);
}
```

当所有 `k1` 签发的旧 Token 过期后，只需调用 `g_keyring.revoke("k1")` 即可立即作废 `k1`，全程零停机、零用户掉线。

## 2.3 细粒度 RBAC + ResourceAcl 权限矩阵

对于多租户与跨主体（人类 `Human`、AI 代理 `Agent`、机器服务 `Machine`）场景，`kboot-auth` 内置了完整的 `Principal` + `ResourceAcl` + `GrantEntry` 授权模型：

```k
let actor = Principal {
    kind: kboot_auth::PrincipalKind.Human,
    email: "bob@acme.io",
    role: "member",          // 角色等级：owner(40) > admin(30) > member(20) > viewer(10)
    workspace_id: "ws_acme",
    ..
};
let doc = ResourceAcl {
    owner_kind: "human",
    owner_id: "alice@acme.io",
    owner_email: "alice@acme.io",
    visibility: "private",
    workspace_id: "ws_acme",
};
var grants: GrantEntry[1] = [
    GrantEntry { grantee_kind: "human", grantee_id: "bob@acme.io", can_read: true, can_act: false, can_share: false }
];

// 便捷布尔检查或直接生成 403 DomainError
assert(actor.can_read(doc, grants[..]));
let err = actor.authorize(doc, grants[..], kboot_auth::Right.Admin);
if !err.is_ok() { let _ = resp.error(err); return; } // 自动输出 HTTP 403
```

## 2.4 13 个零反射校验装饰器与 422 一次性汇总

在 DTO 结构体字段上直接组合声明式校验与 JSON 映射装饰器：

```k
struct CreateTenantInput {
    @Required @Slug
    slug: u8[..63] = "",

    @Required @MinLen(2) @MaxLen(80)
    name: u8[..127] = "",

    @Required @Email @JsonName("ownerEmail")
    owner_email: u8[..127] = "",

    @Range(1, 10000) @JsonName("seatLimit")
    seat_limit: i64 = 10,

    @OneOf("starter,pro,enterprise")
    plan: u8[..31] = "starter",

    @PublicUrl @JsonName("webhookUrl")
    webhook_url: u8[..255] = "",

    @Sensitive @JsonIgnore @JsonName("adminPassword")
    admin_password: u8[..127] = "",
}
```

在路由处理器中仅需两行代码即可完成 JSON 解析、字段映射与全量错误汇总：

```k
@Post("/v1/tenants")
@RequireRole("admin")
@Throttle(30, 60000)
async fn kboot_routes::create_tenant(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var input = CreateTenantInput { .. };
    // 解析失败返回 400；任一装饰器校验失败一次性收集全部错误并返回 422 JSON
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    // 记录审计日志时使用 format_safe_json：@Sensitive 字段自动替换为 [REDACTED]
    var safe_audit: u8[>..] = [];
    kboot_validation::format_safe_json(input, safe_audit);
    // ...
}
```

`@PublicUrl` 底层执行严格的 SSRF 拦截：拒绝非 `http`/`https` 协议（如 `file://`、`gopher://`）、拒绝回环 `127.0.0.0/8` / `::1`、私网 RFC1918（`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`）、链路本地云元数据地址 `169.254.169.254` 以及十进制/八进制/十六进制混淆 IP。

## 2.5 三态 `kboot_validation::Patch<T>` 彻底根治 PATCH 误置空

传统 JSON 反序列化无法区分“客户端没传 `webhook_url`（保持原值）”和“客户端显式传 `\"webhook_url\": null`（清空该字段）”。KBoot 提供原生三态代数类型：

```k
enum Patch<T> {
    Missing,            // 请求中未出现该字段 -> 保持不变
    Null,               // 请求中显式传入 null -> 清空或报错
    Present { value: T }, // 请求中传入有效新值 -> 校验并覆盖
}
```

使用 `match` 时注意两点：**每个分支末尾必须带逗号**，且 `Present v` 的载体字段名是 `v.value`：

```k
fn apply_tenant_patch(
    tenant: kboot_models::Tenant&,
    name_p: kboot_validation::Patch<u8[..127]>,
    hook_p: kboot_validation::Patch<u8[..255]>
) -> DomainError {
    match name_p {
        Missing => {},
        Null => { return kboot_ddd::err_validation("name", "tenant name cannot be null"); },
        Present v => {
            if v.value.len < 2 { return kboot_ddd::err_validation("name", "min length 2"); }
            tenant.name = v.value;
        },
    }
    match hook_p {
        Missing => {},
        Null => { tenant.webhook_url = ""; },
        Present u => {
            if !kboot_validation::is_safe_public_url(u.value[..]) {
                return kboot_ddd::err_validation("webhook_url", "SSRF blocked");
            }
            tenant.webhook_url = u.value;
        },
    }
    return kboot_ddd::ok_err();
}
```

## 2.6 常见陷阱与排障

| 现象 | 根因 | 解决方案 |
| :--- | :--- | :--- |
| `match patch { Present v => v.len }` 编译报错 | `Present` 变体是结构体载荷 `{ value: T }` | 改为 `v.value.len` 与 `v.value[..]` |
| `POST` 限流在单元测试中触发 `429` | 多个测试共享了同一个未 `reset` 的 `RateLimiter` | 每个独立测试用局部变量 `var rl = RateLimiter { .. };` |
| `@RequireRole("operator")` 拒绝了 `"admin"` | 守卫回调写了 `rc.role == min_role` 精确比较 | 改用 `kboot_auth::role_at_least(rc.role[..], min_role)` |

## 2.7 动手练习

1. 参考 [examples/orders_api/tests/test_orders_api.k](../../../examples/orders_api/tests/test_orders_api.k.html)，为 `/v1/orders` 新增一个 `@Patch("/v1/orders/{id}")` 接口，使用 `kboot_validation::Patch<u8[..31]>` 更新 `status`。
2. 编写测试验证 `kboot_validation::is_safe_public_url("http://169.254.169.254/latest/meta-data/")` 与 `http://2130706433/`（十进制 `127.0.0.1`）均返回 `false`。
3. 实践 `JwtKeyRing` 轮换测试：同时注册 `k1`/`k2`，吊销 `k1` 后确认旧 Token 返回 `401` 而新 Token 依然 `200`。

- 上一章：[第 1 章 · 心智模型与 5 命名空间](ch01-mental-model.html)
- 下一章：[第 3 章 · DDD 聚合、Money 与 DomainError](ch03-ddd-modeling.html)
- 延伸参考：[kboot-http 路由与装饰器](../packages/kboot-http.html) · [kboot-auth JWT 与 RBAC](../packages/kboot-auth-jwt-rbac.html) · [kboot-validation Patch<T>](../packages/kboot-validation-patch-json.html)
