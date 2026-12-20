# `kboot-realtime`: Injection-Safe SSE & Pure-K Redis RESP Client

> **Source**: `packages/kboot-realtime/kboot_realtime.k` (L149–L154, L625–L839, L914–L977)  
> **Role**: CRLF-sanitized Server-Sent Events with cursor replay (`WakeHub` + `kboot_http::sse_begin` / `sse_send` / `sse_keepalive`) and a zero-`hiredis` pure-K Redis RESP client for multi-node Pub/Sub fanout.

## 1. Safe SSE & Pure-K Redis RESP API

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `kboot_http::sse_begin` / `sse_send` / `sse_keepalive` | SSE stream lifecycle | Sanitizes `\r`/`\n` to prevent SSE frame injection; emits `: keepalive` |
| `hub_flush_sse` | `hub_flush_sse(hub, channel, cursor_seq&, sock) -> i64` | Flushes all events with `seq > cursor_seq` and advances cursor |
| `redis_connect` / `redis_close` | `redis_connect(host, port, timeout_ms) -> RedisClient` | Opens pure-K TCP Redis connection with auto-reconnect support |
| `resp_cmd2` / `resp_cmd3` / `resp_cmd_set_px` | RESP array encoders | Builds `*N\r\n$...\r\n` wire commands including `SET k v PX ttl_ms` |
| `redis_exec` / `resp_parse_reply` | `redis_exec(rc&, wire, out&) -> i32` | Executes RESP command and parses `+`/`-`/`:`/`$` replies |
| `redis_publish` / `redis_publish_checked` | `redis_publish_checked(rc&, channel, payload) -> bool` | Cross-instance Pub/Sub fanout for scaled `WsHub` / `WakeHub` deployments |

- Previous: [WsHub & Presence](kboot-realtime-hub.html) · Textbook: [Chapter 6](../tutorial/ch06-realtime-inertia.html)
