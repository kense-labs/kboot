# `kboot-realtime`：`WsHub` 房间广播、`PresenceRegistry` 与 `WakeHub`

> **源码位置**：`packages/kboot-realtime/kboot_realtime.k`（L449–L562, L840–L1217）  
> **形式化验证**：`specs/tla/WsHubLifecycle.tla`（NoStaleFdKill · CleanDisconnectSafety）

## 1. 三大实时内存注册表（均为 `root struct`）

所有三者均声明为 `root struct`，应在模块级（`var g_ws_hub = WsHub { .. };`）或 `main()` 局部持有并按 `&` 传参，内部自带细粒度并发锁：

### A. `WsHub`：带 `conn_gen` 代际围栏的房间广播中心

| 函数 / 流畅方法 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `ws_hub_subscribe_gen` / `hub.subscribe_gen` | `subscribe_gen(hub, room, client_id, sock) -> i64` | 将 `sock` 加入 `room` 并颁发全局单调递增连接代际号 `conn_gen` |
| `ws_hub_subscribe` / `hub.subscribe` | `subscribe(hub, room, client_id, sock) -> WsHub&` | 快捷订阅（测试或单线程场景） |
| `ws_hub_close_client_fenced` / `hub.close_client_fenced` | `close_client_fenced(hub, sock, conn_gen) -> bool` | **推荐生产清理方式**：仅当当前槽位的代际号仍等于 `conn_gen` 时才移除并关闭，彻底杜绝操作系统复用 `fd` 导致的“旧连接误杀新连接” |
| `ws_hub_unsubscribe` / `hub.unsubscribe` | `unsubscribe(hub, sock) -> i64` | 从所有房间摘除订阅（不关闭底层 fd） |
| `ws_hub_broadcast_text` / `hub.broadcast_text` | `broadcast_text(hub, room, payload) -> i64` | 向房间内全部活跃订阅者广播文本帧（按每 socket 写锁防帧交错，写失败自动剔除死连接），返回成功投递数 |
| `ws_hub_room_count` / `hub.room_count` | `room_count(hub, room) -> i64` | 查询房间当前在线订阅数 |

### B. `PresenceRegistry`：多人协同在线花名册

| 函数 / 流畅方法 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `presence_heartbeat` / `reg.heartbeat` | `heartbeat(reg, room, member_id, meta_json, now_ms) -> PresenceRegistry&` | 刷新成员在线时间戳与元数据（经 `safe_meta_json` 防畸形 JSON 注入） |
| `presence_leave` / `reg.leave` | `leave(reg, room, member_id) -> bool` | 成员主动离线摘除 |
| `presence_prune_expired` / `reg.prune` | `prune(reg, ttl_ms, now_ms) -> i64` | 摘除超过 `ttl_ms` 未心跳的超时成员 |
| `presence_list_json` / `reg.list_json` | `list_json(reg, room, out&) -> i64` | 导出该房间全部在线成员 JSON 数组并返回人数 |

### C. `WakeHub`：有序游标唤醒中心

| 函数 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `hub_publish_at` / `hub_publish` | `hub_publish(hub, channel, event_name, data_json) -> i64` | 写入递增序号 `seq` 的轻量事件并返回最新 `seq` |
| `hub_publish_ui_wake` | `hub_publish_ui_wake(hub, workspace_id, topic) -> i64` | 发布 UI 局部刷新唤醒信号（如通知 Inertia 前端执行 Partial Reload） |
| `hub_publish_agent_wake` | `hub_publish_agent_wake(hub, workspace_id, kind) -> i64` | 发布后台 Agent / Worker 唤醒信号 |
| `hub_flush_sse` | `hub_flush_sse(hub, channel, cursor_seq&, sock) -> i64` | 将 `seq > cursor_seq` 的增量事件批量刷写至 SSE socket 并推进游标 |

## 2. 完整实时协同广播测试范式

```k
var hub = WsHub { .. };
var reg = PresenceRegistry { .. };
let gen = hub.subscribe_gen("board:live", "usr_alice", server_sock);
let _ = reg.heartbeat("board:live", "usr_alice", "{\"cursor\":\"col-1\"}", 1000);
assert(hub.room_count("board:live") == 1);
assert(hub.broadcast_text("board:live", "{\"task\":\"ship\"}") == 1);
assert(hub.close_client_fenced(server_sock, gen));
```

- 上一篇：[kboot-realtime · WebSocket 握手与帧协议](kboot-realtime.html)
- 下一篇：[kboot-realtime · 防注入 SSE 与纯 K Redis RESP](kboot-realtime-sse-redis.html)
