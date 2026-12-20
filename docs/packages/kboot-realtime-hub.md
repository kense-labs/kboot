# `kboot-realtime`: `WsHub`, `PresenceRegistry` & `WakeHub`

> **Source**: `packages/kboot-realtime/kboot_realtime.k` (L449–L562, L840–L1217)  
> **Formal Proof**: `specs/tla/WsHubLifecycle.tla` (`NoStaleFdKill`, `CleanDisconnectSafety`)

## 1. Three In-Memory Realtime Hubs (All `root struct`)

| Hub | APIs | Guarantees |
| :--- | :--- | :--- |
| **`WsHub`** | `hub.subscribe_gen(room, client_id, sock) -> conn_gen`, `hub.broadcast_text(room, payload) -> i64`, `hub.close_client_fenced(sock, conn_gen) -> bool`, `hub.room_count(room)` | Monotonic `conn_gen` fencing ensures a delayed teardown never kills a new connection reusing the same OS `fd`; dead sockets are pruned automatically during broadcast |
| **`PresenceRegistry`** | `reg.heartbeat(room, member_id, meta_json, now_ms)`, `reg.leave(room, member_id)`, `reg.prune(ttl_ms, now_ms)`, `reg.list_json(room, out&)` | Sanitizes metadata JSON and evicts silent peers past `ttl_ms` |
| **`WakeHub`** | `hub_publish(hub, ch, ev, data)`, `hub_publish_ui_wake(hub, ws, topic)`, `hub_publish_agent_wake(hub, ws, kind)`, `hub_flush_sse(hub, ch, cursor_seq&, sock)` | Monotonic per-channel sequence numbers for lossless SSE reconnect replay |

```k
var hub = WsHub { .. };
let gen = hub.subscribe_gen("board:live", "usr_alice", peer_sock);
assert(hub.broadcast_text("board:live", "{\"event\":\"updated\"}") == 1);
assert(hub.close_client_fenced(peer_sock, gen));
```

- Previous: [RFC 6455 WS & Handshake](kboot-realtime.html) · Next: [Safe SSE & Redis RESP](kboot-realtime-sse-redis.html)
