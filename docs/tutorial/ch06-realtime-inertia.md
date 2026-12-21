# Chapter 6: Realtime Collaboration (WebSocket, Presence, SSE) & Inertia.js v2

> **Goals**: Ship RFC 6455 WebSocket room broadcasts (`WsHub` with generation fencing), `PresenceRegistry`, cursor-replaying SSE (`WakeHub`), pure-K Redis RESP fanout, and Inertia.js v2 partial prop reloads from one native binary.

## 6.1 Origin-Checked WebSocket Handshake & Generation Fencing (`WsHubLifecycle.tla`)

```k
var g_ws_hub = WsHub { .. };
var g_presence = PresenceRegistry { .. };
var g_wake_hub = WakeHub { .. };

fn handle_ws_upgrade(sock: i64, req: const Request&, resp: Response&, user_id: const u8[:]) -> bool {
    if !kboot_realtime::ws_upgrade_request_with_origin(req, resp, "https://app.kense.ai") {
        return false; // Prevents Cross-Site WebSocket Hijacking (CSWSH)
    }
    let conn_gen = g_ws_hub.subscribe_gen("board:sprint-1", user_id, sock);
    let _ = g_presence.heartbeat("sprint-1", user_id, "{\"role\":\"lead\"}", kboot_ddd::now_ms());
    let _ = g_ws_hub.broadcast_text("board:sprint-1", "{\"event\":\"member_joined\"}");
    defer {
        // Fenced close guarantees a delayed teardown never kills a new connection reusing the same fd
        let _ = g_ws_hub.close_client_fenced(sock, conn_gen);
        let _ = g_presence.leave("sprint-1", user_id);
    }
    return true;
}
```

## 6.2 `PresenceRegistry`, `WakeHub` SSE Replay & Pure-K Redis RESP

- `g_presence.heartbeat(room, member_id, meta_json, now_ms)` refreshes live presence; `g_presence.prune(ttl_ms, now_ms)` removes stale peers; `g_presence.list_json(room, out)` serializes active members.
- `kboot_realtime::hub_publish_ui_wake(g_wake_hub, workspace_id, topic)` emits sequenced wake events; `hub_flush_sse(g_wake_hub, channel, cursor_seq, sock)` replays missed events cleanly with CRLF sanitization.
- For multi-instance horizontal fanout, `kboot_realtime::redis_connect` / `redis_publish_checked` / `resp_cmd_set_px` speak Redis RESP in 100% Pure K.

## 6.3 Inertia.js v2 Full-Stack SPA & Partial Reloads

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
    let q = ShowBoardQuery { slug: kboot_ddd::clip(req.param("slug"), 63) };
    let tasks_json, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, q);
    if !err.is_ok() { let _ = resp.error(err); return; }

    var page = InertiaPage { .. };
    let _ = page.init("Boards/Show", req.path_str(), "assets-v2.4")
        .with_title("Sprint Board")
        .prop_str("boardSlug", req.param("slug"))
        .prop_raw("tasks", tasks_json[..]);
    page.render_to(req, resp);
}
```

`render_to` automatically outputs hydrated HTML on first visit, filtered JSON on `X-Inertia: true` (`X-Inertia-Partial-Data` / `X-Inertia-Partial-Except`), `409 Conflict` with safe `X-Inertia-Location` on asset version mismatch, and binds `ValidationBag` errors via `.with_errors(bag)`.

## 6.4 Exercises

1. Run `cd examples/taskboard_realtime && k test --locked` and `cd examples/saas_console && k test --locked`.
2. Add a test sending `X-Inertia-Partial-Except: tasks` and assert `boardSlug` remains while `tasks` is excluded.

- Previous: [Chapter 5 · Config & Observability](ch05-config-observability.html)
- Next: [Chapter 7 · Durable Queues, Chains & Cron](ch07-queues-cron.html)
- Reference: [kboot-realtime Hub](../packages/kboot-realtime-hub.html) · [SSE & Redis](../packages/kboot-realtime-sse-redis.html) · [Inertia Partial Reload](../packages/kboot-inertia-partial.html)
