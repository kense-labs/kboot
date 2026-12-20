# `kboot-inertia`：局部 Props 重载（Partial Reload）与带宽优化

> **源码位置**：`packages/kboot-inertia/kboot_inertia.k`（L90–L160）  
> **核心职责**：完整支持 Inertia v2 的 `X-Inertia-Partial-Component`、`X-Inertia-Partial-Data`（白名单）与 `X-Inertia-Partial-Except`（黑名单）过滤协议，只向前端下发真正变更的 Props。

## 1. 协议过滤规则详解

当用户在页面内执行排序、筛选或收到 `WakeHub` 实时唤醒信号时，前端会发起 `router.reload({ only: ['tasks'] })` 或 `router.reload({ except: ['heavyStats'] })`。`kboot-inertia` 按以下严格规则过滤输出（`render_page_json_filtered`）：

1. **组件名必须精确匹配**：仅当请求头 `X-Inertia-Partial-Component == p.component` 时才激活局部过滤；若组件不一致（跨页跳转），自动返回全量 Props。
2. **白名单 `X-Inertia-Partial-Data`**：逗号分隔字段名列表（经 `in_partial_list` 精确匹配）；命中时仅序列化列出的 Props。
3. **黑名单 `X-Inertia-Partial-Except`**：Inertia v2 新增特性，允许排除已知未变的大字段，其余全部返回；当 `only` 与 `except` 同时存在时，`except` 优先生效剔除指定字段。
4. **安全响应头**：自动附加 `Vary: X-Inertia` 防止 CDN / 浏览器错误复用 JSON 与 HTML 缓存。

## 2. 服务端按需延迟查询优化技巧

在数据库查询特别昂贵的页面上，可在控制器内提前检查 `req.header("X-Inertia-Partial-Data")` 跳过不需要的 SQL 查询：

```k
let partial_only = req.header("X-Inertia-Partial-Data");
let partial_comp = req.header("X-Inertia-Partial-Component");
let is_partial = partial_comp == "Boards/Show" && partial_only.len > 0;

// 仅在全量加载或前端明确点名 "tasks" 时才查数据库
if !is_partial || kboot_inertia::in_partial_list(partial_only, "tasks") {
    var tasks_json: u8[>..] = [];
    let _, _ = kboot_orm::paginate_model_json<kboot_models::Task>(ctx.db, "id", false, 1, 50, tasks_json);
    let _ = page.prop_raw("tasks", tasks_json[..]);
}
```

## 3. 单元测试验证 Partial Reload 与 409 版本刷新

```k
var page = InertiaPage { .. };
let _ = page.init("Console/Tenants", "/console/tenants", "v2")
    .prop_str("region", "ap-east-1")
    .prop_int("total", 42);

var req = Request { method: "GET", path: "/console/tenants", .. };
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia", value: "true" });
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Version", value: "v2" });
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Partial-Component", value: "Console/Tenants" });
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Partial-Data", value: "total" });

var resp = Response { .. };
page.render_to(req, resp);
assert(resp.status == 200);
assert(find(resp.body, "\"total\":42") >= 0);
assert(find(resp.body, "ap-east-1") < 0); // 未点名字段已被精确过滤
```

- 上一篇：[kboot-inertia · Inertia v2 协议与首屏水合](kboot-inertia.html)
- 下一篇：[kboot-inertia · 表单错误回显与防开放重定向](kboot-inertia-forms.html)
