# 第 6 章：实时协同（WebSocket / SSE / Presence）与 Inertia.js v2

> 本章目标：在同一个纯 K 原生二进制中同时交付实时协同推送（RFC 6455 WebSocket、`WsHub` 房间广播、`PresenceRegistry` 在线花名册、`WakeHub` 游标 SSE、纯 K Redis RESP）与现代全栈 SPA（Inertia.js v2 首屏 HTML 水合、局部 Props 重载与表单错误回显）。

## 6.1 RFC 6455 WebSocket 握手与防 CSWSH（跨站劫持）

浏览器发起 WebSocket 升级请求时会自动携带 Cookie，若服务端不校验 `Origin` 头，攻击者网页即可静默建立到你的 WebSocket 连接（Cross-Site WebSocket Hijacking）。

`kboot-realtime` 提供了带严格源校验的升级函数 `ws_upgrade_request_with_origin`：

```k
var g_ws_hub = WsHub { .. };
var g_presence = PresenceRegistry { .. };
var g_wake_hub = WakeHub { .. };

fn handle_ws_upgrade(sock: i64, req: const Request&, resp: Response&, user_id: const u8[:]) -> bool {
    // 1. 校验 Upgrade/Connection/Sec-WebSocket-Key 与 Origin 白名单
    if !kboot_realtime::ws_upgrade_request_with_origin(req, resp, "https://app.kense.ai") {
        return false; // 自动填写 400/403 拒绝响应
    }
    // 2. 订阅房间并拿到单调递增连接代际号 conn_gen（防止 fd 复用引发误杀）
    let conn_gen = g_ws_hub.subscribe_gen("board:sprint-1", user_id, sock);
    let _ = g_presence.heartbeat("sprint-1", user_id, "{\"role\":\"lead\"}", kboot_ddd::now_ms());

    // 3. 广播在线变更；连接关闭时必须用带代际围栏的 close_client_fenced
    let _ = g_ws_hub.broadcast_text("board:sprint-1", "{\"event\":\"member_joined\"}");
    defer {
        let _ = g_ws_hub.close_client_fenced(sock, conn_gen);
        let _ = g_presence.leave("sprint-1", user_id);
    }
    return true;
}
```

> **为什么需要 `subscribe_gen` + `close_client_fenced`？**
> 操作系统会快速复用刚关闭的 TCP `fd`。如果旧连接的延迟清理回调直接按 `sock` 关闭，可能把刚复用到同一 `fd` 的新连接错误断开！`WsHubLifecycle.tla` 通过单调 `conn_gen` 围栏在形式化模型中证明了：**并发广播与断连重连期间零脏写、零误关新连接**。

## 6.2 `PresenceRegistry` 在线花名册与超时摘除

多人协同看板需要实时显示“谁正在查看当前页面”。`PresenceRegistry`（`root struct`）按 `(channel, member_id)` 记录最后心跳时间戳与安全 JSON 元数据（`safe_meta_json` 防止注入非法 JSON）：

```k
// 客户端每 15 秒发送一次心跳
let now = kboot_ddd::now_ms();
let _ = g_presence.heartbeat("sprint-1", "usr_alice", "{\"cursor\":\"col-2\"}", now);

// 后台定时器每 10 秒摘除超过 45 秒未心跳的离线成员
let pruned = g_presence.prune(45000, now);

// 导出某频道当前在线成员 JSON 数组
var members_json: u8[>..] = [];
let count = g_presence.list_json("sprint-1", members_json);
```

## 6.3 防注入 SSE 与 `WakeHub` 游标回放

对于单向通知（如 AI Agent 进度推送、列表刷新信号），Server-Sent Events（SSE）比 WebSocket 更省资源且天然穿透企业代理。`kboot-realtime` 的 `WakeHub` 为每个频道维护递增序号 `seq`，客户端断线重连只需传回上次的 `cursor_seq` 即可无漏回放：

```k
// 1. 在领域事件监听器中发布轻量唤醒信号（不传输大对象，让 UI 局部刷新）
let seq = kboot_realtime::hub_publish_ui_wake(g_wake_hub, "ws_acme", "tasks");

// 2. SSE 连接循环中按游标增量推送（内部自动过滤 CR/LF 防止 SSE 帧注入）
var cursor: i64 = 0;
if kboot_http::sse_begin(sock, origin, "https://app.kense.ai", resp) {
    let sent = kboot_realtime::hub_flush_sse(g_wake_hub, "ui:ws_acme", cursor, sock);
    let _ = kboot_http::sse_keepalive(sock);
}
```

如果系统扩展为多实例水平部署，可使用纯 K 实现的 `RedisClient`（`redis_connect` / `redis_publish_checked` / `resp_cmd_set_px`）通过 Redis Pub/Sub 跨进程扇出 `WakeHub` / `WsHub` 消息，依然零 C 依赖！

## 6.4 Inertia.js v2 全栈 SPA：无需单独维护 REST + BFF 两套接口

借助 `kboot-inertia`，你的 KBoot 路由直接向 React / Vue / Svelte 前端组件喂入类型安全的页面 Props：
- **首次浏览器访问（无 `X-Inertia` 请求头）**：输出完整 HTML 文档，将转义后的 JSON 嵌入 `<div id="app" data-page="...">`，前端零额外 AJAX 即可首屏水合。
- **站内链接跳转（带 `X-Inertia: true`）**：返回 `application/json` + `Vary: X-Inertia`，前端无缝切换页面组件。
- **局部 Props 重载（带 `X-Inertia-Partial-Component` + `X-Inertia-Partial-Data` 或 `X-Inertia-Partial-Except`）**：后端只序列化前端点名的字段，大幅节省带宽与序列化 CPU。
- **资源版本漂移（`X-Inertia-Version` 不匹配）**：自动返回 `409 Conflict` + `X-Inertia-Location`，指示浏览器整页刷新加载新版本前端静态资源（同时用 `is_safe_inertia_location` 拒绝 `//evil.com` 与 `javascript:` 开放重定向攻击）。

```k
@Query("boards.show")
struct ShowBoardQuery { slug: u8[..63] = "" }

@QueryHandler("boards.show")
async fn kboot_queries::ask(ctx: const BoardCtx&, q: ShowBoardQuery) -> u8[>..], DomainError {
    let _ = q;
    var tasks_json: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Task>(ctx.db, "id", false, 1, 50, tasks_json);
    return tasks_json, err;
}

@Get("/boards/{slug}")
async fn kboot_routes::show_board(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    let slug = req.param("slug");
    let q = ShowBoardQuery { slug: kboot_ddd::clip(slug, 63) };
    let tasks_json, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, q);
    if !err.is_ok() { let _ = resp.error(err); return; }

    var members_json: u8[>..] = [];
    let _ = g_presence.list_json(slug, members_json);

    var page = InertiaPage { .. };
    let _ = page.init("Boards/Show", req.path_str(), "assets-v2.4")
        .with_title("Sprint Board")
        .prop_str("boardSlug", slug)
        .prop_raw("tasks", tasks_json[..])
        .prop_raw("onlineMembers", members_json[..]);
    page.render_to(req, resp);
}
```

当表单提交校验失败时，用 `.with_errors(bag)` 把 `ValidationBag` 的所有字段错误原样注入 `props.errors`，前端 Inertia `useForm()` 自动绑定到对应输入框！

## 6.5 动手练习

1. 运行完整实战项目 `cd examples/taskboard_realtime && k test --locked` 与 `cd examples/saas_console && k test --locked`，观察真实 TCP Socket WebSocket 广播与 Inertia v2 局部重载的断言逻辑。
2. 尝试在测试中构造 `X-Inertia-Partial-Except: tasks`，验证响应 JSON 中保留 `boardSlug` 与 `onlineMembers` 而排除了 `tasks`。

- 上一章：[第 5 章 · 配置审计、脱敏日志与 Prometheus 指标](ch05-config-observability.html)
- 下一章：[第 7 章 · 持久化队列、租约围栏、父子链与 Cron](ch07-queues-cron.html)
- 延伸参考：[kboot-realtime WsHub 与 Presence](../packages/kboot-realtime-hub.html) · [kboot-realtime SSE 与 Redis](../packages/kboot-realtime-sse-redis.html) · [kboot-inertia 局部重载](../packages/kboot-inertia-partial.html)
