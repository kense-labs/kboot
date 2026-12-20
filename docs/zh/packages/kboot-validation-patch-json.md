# `kboot-validation`：三态 `Patch<T>`、零宏 JSON / Form 编解码与 JSON Schema

> **源码位置**：`packages/kboot-validation/kboot_validation.k`（L32–L50, L166–L180, L648–L1120）  
> **核心职责**：用代数类型 `Patch<T>` 彻底解决 REST `PATCH` 接口“未传 vs 显式置空”歧义，并提供零反射的 `to_json<T>`、`from_json<T>`、`from_urlencoded_checked<T>` 与 `json_schema<T>`。

## 1. 三态 `kboot_validation::Patch<T>` 完整语义

> **重要提醒**：`kboot.prelude` 中的裸 `Patch` 是 HTTP 路由装饰器 `@Patch`（`kboot_http::Patch`）；三态局部更新枚举请始终写作 `kboot_validation::Patch<T>`！

```k
enum Patch<T> {
    Missing,              // 字段在请求中完全省略 -> 保持数据库原值不变
    Null,                 // 字段显式传入 null -> 清空为默认值或返回业务校验错
    Present { value: T }, // 字段传入了具体新值 -> 通过 v.value 读取并校验覆盖
}
```

| 辅助函数 / 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `patch_is_missing` / `p.is_missing()` | `is_missing<T>(p) -> bool` | 是否为 `Missing` |
| `patch_is_null` / `p.is_null()` | `is_null<T>(p) -> bool` | 是否为 `Null` |
| `patch_is_present` / `p.is_present()` | `is_present<T>(p) -> bool` | 是否为 `Present { value }` |
| `p.unwrap_or(fallback)` | `unwrap_or<T>(p, fallback: T) -> T` | 仅 `Present` 返回新值，其余返回 `fallback` |
| `p.if_present() { v => ... }` | `if_present<T, F>(p)` | 仅当 `Present` 时执行回调 |

### 正确 `match` 写法（含 `v.value` 与尾随逗号）

```k
fn apply_tenant_patch(
    tenant: kboot_models::Tenant&,
    name_p: kboot_validation::Patch<u8[..127]>,
    webhook_p: kboot_validation::Patch<u8[..255]>
) -> DomainError {
    match name_p {
        Missing => {},
        Null => { return kboot_ddd::err_validation("name", "name is required"); },
        Present v => {
            if v.value.len < 2 { return kboot_ddd::err_validation("name", "min length 2"); }
            tenant.name = v.value;
        },
    }
    match webhook_p {
        Missing => {},
        Null => { tenant.webhook_url = ""; }, // 显式清空已配置的 Webhook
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

## 2. 零宏 JSON、Form 编解码与 JSON Schema 生成

| 函数 | 签名 | 行为与安全边界 |
| :--- | :--- | :--- |
| `to_json<T>` | `to_json<T>(val, out&)` | 编译期按 `@JsonName` / `@JsonIgnore` 序列化任意结构体 |
| `from_json<T>` | `from_json<T>(src, target&) -> bool` | 编译期反序列化 JSON，严格校验 UTF-8 合法性（`is_valid_utf8_strict`）与整数范围溢出 |
| `from_urlencoded_checked<T>` | `from_urlencoded_checked<T>(src, target&) -> i64, bool` | 解析 `application/x-www-form-urlencoded` 表单或 Query String，返回成功绑定字段数与解析状态 |
| `from_urlencoded<T>` | `from_urlencoded<T>(src, target&) -> i64` | 宽容解析模式，返回成功绑定字段数 |
| `json_schema<T>` | `json_schema<T>(sample, out&)` | 编译期根据字段类型、`@Required`、`@MinLen`、`@MaxLen`、`@Range`、`@OneOf` 自动生成 JSON Schema Draft-2020-12 |

```k
// 自动从 DTO 生成 JSON Schema（可直接挂入 OpenAPI / AI Tool Call 参数契约）
var sample = CreateTenantInput { .. };
var schema: u8[>..] = [];
kboot_validation::json_schema(sample, schema);
```

- 上一篇：[kboot-validation · 13 装饰器与 422 校验](kboot-validation.html)
- 下一篇：[kboot-validation · @Sensitive 脱敏与 @PublicUrl 防 SSRF](kboot-validation-security.html)
