# `kboot-inertia`：Inertia.js v2 协议内核、首屏 HTML 水合与流畅 API

> **所属子包**：`packages/kboot-inertia/kboot_inertia.k`（247 行，100% Pure K）  
> **核心职责**：零外部模板引擎实现完整 Inertia.js v2 协议，让 KBoot 后端直接驱动 React / Vue / Svelte 单页应用——无需额外维护一套 BFF 或重复的客户端路由状态同步代码。

## 1. Inertia.js v2 双模渲染机制

每次调用 `page.render_to(req, resp)` 时，`kboot-inertia` 自动根据请求头在 3 种协议模式间切换：

| 请求特征 | HTTP 状态码 | 响应类型与头 | 用途 |
| :--- | :---: | :--- | :--- |
| 普通浏览器首次访问（无 `X-Inertia`） | `200` | `text/html`（内嵌 HTML 转义的 `data-page="..."`） | 首屏一次性下发初始 Props，零额外 AJAX 瀑布流 |
| SPA 站内导航（`X-Inertia: true` 且版本一致） | `200` | `application/json` + `X-Inertia: true` + `Vary: X-Inertia` | 无刷新切换前端页面组件 |
| 资源版本漂移（`GET` 且 `X-Inertia-Version != p.version`） | `409` | `X-Inertia-Location: <safe_url>` | 提示浏览器执行整页刷新以拉取新版 JS/CSS Bundle |

## 2. `InertiaPage`（`root struct`）完整 API 参考

| 函数 / 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `page_init` / `p.init` | `init(p, component, url, version) -> InertiaPage&` | 初始化组件名（如 `"Console/Tenants"`）、当前 URL 与静态资源版本号 |
| `p.with_title` | `with_title(p, title) -> InertiaPage&` | 设置首屏 HTML `<title>` |
| `page_prop_raw` / `p.prop_raw` | `prop_raw(p, key, raw_json) -> InertiaPage&` | 直接嵌入已序列化 JSON（如 ORM `paginate_model_json` 输出），零二次序列化 |
| `page_prop_str` / `p.prop_str` | `prop_str(p, key, val) -> InertiaPage&` | 写入 JSON 转义字符串 Prop |
| `page_prop_int` / `p.prop_int` | `prop_int(p, key, val) -> InertiaPage&` | 写入整数 Prop |
| `page_prop_bool` / `p.prop_bool` | `prop_bool(p, key, val) -> InertiaPage&` | 写入布尔 Prop |
| `page_with_validation_errors` / `p.with_errors` | `with_errors(p, bag) -> InertiaPage&` | 将 `ValidationBag` 错误注入 `props.errors` 供前端 `useForm()` 自动高亮 |
| `render` / `p.render_to` | `render_to(p, req, resp)` | 按 Inertia v2 协议写入最终 HTML / JSON / 409 响应 |

## 3. 完整控制器渲染示例

```k
@Get("/console/tenants")
@RequireAuth
async fn kboot_routes::console_tenants(ctx: const ConsoleCtx&, req: Request&, resp: Response&) {
    var rows: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Tenant>(ctx.db, "slug", false, 1, 20, rows);
    if !err.is_ok() { let _ = resp.error(err); return; }

    var page = InertiaPage { .. };
    let _ = page.init("Console/Tenants", "/console/tenants", ctx.asset_version[..])
        .with_title("KBoot SaaS Control Plane")
        .prop_raw("tenants", rows[..])
        .prop_str("region", "ap-east-1")
        .prop_bool("canCreate", true);
    page.render_to(req, resp);
}
```

- 下一篇：[kboot-inertia · 局部 Props 重载与带宽优化](kboot-inertia-partial.html) · [kboot-inertia · 表单错误回显与防开放重定向](kboot-inertia-forms.html)
- 实战项目：[examples/saas_console/](../../../examples/saas_console/main.k.html) · [examples/taskboard_realtime/](../../../examples/taskboard_realtime/main.k.html)
