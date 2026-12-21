# `kboot-inertia`：表单校验错误回显、XSS 转义与防开放重定向

> **源码位置**：`packages/kboot-inertia/kboot_inertia.k`（L70–L123, L161–L209）  
> **核心职责**：将 `kboot-validation` 的 `ValidationBag` 无缝桥接到前端表单组件，同时在协议层内建两道关键安全防线——HTML 属性严格转义（防 XSS）与 `X-Inertia-Location` 开放重定向防护。

## 1. 无缝桥接 `ValidationBag` 到 Inertia `props.errors`

前端 React / Vue 使用 Inertia `useForm()` 提交表单时，后端无需单独拼装错误对象，直接调用 `page.with_errors(bag)` 即可把所有校验错误按 `{"field": "message"}` 结构注入 `props.errors`：

```k
@Post("/v1/tenants")
async fn kboot_routes::create_tenant(ctx: const ConsoleCtx&, req: Request&, resp: Response&) {
    var input = CreateTenantInput { .. };
    var bag = ValidationBag { .. };
    if !kboot_validation::bind_validate_json(req.body[..], input, bag) {
        if req.header("X-Inertia") == "true" {
            // Inertia 表单请求：直接回传 props.errors 供前端高亮对应输入框
            var page = InertiaPage { .. };
            let _ = page.init("Console/Tenants", "/console/tenants", ctx.asset_version[..])
                .with_errors(bag);
            page.render_to(req, resp);
        } else {
            // 纯 API 客户端请求：输出标准 422 JSON
            var err422: u8[>..] = [];
            bag.format_422_json(err422);
            let _ = resp.json(422, err422[..]);
        }
        return;
    }
    // ...
}
```

## 2. 两道内建 Web 安全防线

| 攻击面 | KBoot 内建防御函数 | 拦截规则 |
| :--- | :--- | :--- |
| **开放重定向（Open Redirect）** | `kboot_inertia::is_safe_inertia_location(url)` | 仅允许以单个 `/` 开头的站内相对路径，**严禁** `//evil.com`（协议相对 URL）、`http://evil.com`、`javascript:...` 以及任何 `\r`/`\n`/控制字节；非法地址在 409 响应中自动回落安全根路径 `/` |
| **首屏水合 XSS 注入** | `kboot_inertia::html_escape_attr(src, out)` | 将首屏 `<div id="app" data-page="...">` 中的 `&`、`"`、`'`、`<`、`>` 全部实体转义，阻止用户输入包含 `"></div ><script>` 闭合标签发起反射/存储型 XSS |

## 3. 安全单元测试范式

```k
// 验证防开放重定向白名单
assert(kboot_inertia::is_safe_inertia_location("/console/tenants?page=2"));
assert(!kboot_inertia::is_safe_inertia_location("//evil.com/phish"));
assert(!kboot_inertia::is_safe_inertia_location("https://evil.com/"));
assert(!kboot_inertia::is_safe_inertia_location("javascript:alert(1)"));
assert(!kboot_inertia::is_safe_inertia_location("/ok\r\nSet-Cookie: evil=1"));
```

- 上一篇：[kboot-inertia · 局部 Props 重载与性能](kboot-inertia-partial.html)
- 教材配套：[第 6 章 · 实时协同与 Inertia.js v2](../tutorial/ch06-realtime-inertia.html)
