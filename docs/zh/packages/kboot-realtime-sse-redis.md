# `kboot-realtime`：防注入 SSE 推送与 100% 纯 K Redis RESP 客户端

> **源码位置**：`packages/kboot-realtime/kboot_realtime.k`（L149–L154, L625–L839, L914–L977）  
> **核心职责**：提供自动防御 CRLF 帧注入的 Server-Sent Events（SSE）游标推送，以及零 `hiredis` C 依赖的 100% 纯 K Redis RESP 协议客户端（用于多实例水平扩展时的跨进程 Pub/Sub 广播与缓存操作）。

## 1. 防注入 SSE（Server-Sent Events）

SSE 以纯文本 `\n\n` 分隔事件帧。若未对 `event:` 或 `data:` 中的 `\r`/`\n` 做净化，攻击者提交带换行的用户名即可注入伪造的 SSE 事件！`kboot-realtime` 通过 `append_sse_sanitized` 与 `kboot_http::sse_begin` / `sse_send` / `sse_keepalive` 从根源阻断注入：

```k
// 启动 SSE 流（自动输出 Content-Type: text/event-stream, Cache-Control: no-cache 与安全 CORS 头）
if kboot_http::sse_begin(sock, origin, "https://app.kense.ai", resp) {
    var cursor_seq: i64 = req.query_int("since", 0);
    // 按游标顺序刷写自上次断开以来的全部 WakeHub 增量事件
    let flushed = kboot_realtime::hub_flush_sse(g_wake_hub, "ui:ws_acme", cursor_seq, sock);
    if flushed == 0 {
        // 定时发送 ": keepalive\n\n" 防止 Nginx / Cloudflare 断开空闲长连接
        let _ = kboot_http::sse_keepalive(sock);
    }
}
```

## 2. 100% 纯 K Redis RESP 客户端 API

当你需要把单机 `WsHub` / `WakeHub` 水平扩展到多台服务器时，直接用内建 `RedisClient` 发布跨节点 Pub/Sub 消息，无需引入任何 C 库：

| 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `redis_connect` | `redis_connect(host, port, timeout_ms) -> RedisClient` | 建立带超时的 TCP 连接并记录重连元数据 |
| `redis_close` | `redis_close(rc&)` | 安全关闭底层 socket |
| `resp_cmd2` / `resp_cmd3` | `resp_cmd3("SET", k, v, wire&)` | 将 2/3 参数命令编码为标准 RESP 数组（`*3\r\n$3\r\n...`） |
| `resp_cmd_set_px` | `resp_cmd_set_px(key, val, ttl_ms, wire&)` | 编码带毫秒过期时间的 `SET key val PX ttl_ms` |
| `resp_parse_reply` | `resp_parse_reply(raw, out&) -> i32` | 解析 RESP 简单字符串（`+`）、错误（`-`）、整数（`:`）与 Bulk String（`$`） |
| `redis_exec` | `redis_exec(rc&, wire, out&) -> i32` | 发送命令并解析响应，连接意外断开时支持自动重连 |
| `redis_publish` / `redis_publish_checked` | `redis_publish_checked(rc&, channel, payload) -> bool` | 向指定 Redis 频道执行 `PUBLISH` 扇出消息（`checked` 校验整数回包 >= 0） |

```k
var rc = kboot_realtime::redis_connect("127.0.0.1", 6379, 2000);
if rc.sock > 0 {
    defer kboot_realtime::redis_close(rc);
    // 1. 跨实例广播实时事件
    let _ = kboot_realtime::redis_publish_checked(rc, "kboot:board:42", "{\"event\":\"task.moved\"}");

    // 2. 带毫秒 TTL 写入 Redis
    var wire: u8[>..] = [];
    var reply: u8[>..] = [];
    kboot_realtime::resp_cmd_set_px("session:s_1", "{\"uid\":\"u_1\"}", 3600000, wire);
    let ok_code = kboot_realtime::redis_exec(rc, wire[..], reply);
}
```

- 上一篇：[kboot-realtime · WsHub、PresenceRegistry 与 WakeHub](kboot-realtime-hub.html)
- 教材配套：[第 6 章 · 实时协同与 Inertia.js v2](../tutorial/ch06-realtime-inertia.html)
