# `kboot-realtime`：RFC 6455 WebSocket 握手、帧编解码与防 CSWSH 劫持

> **所属子包**：`packages/kboot-realtime/kboot_realtime.k`（1,217 行，100% Pure K）  
> **核心职责**：零外部依赖实现完整 RFC 6455 WebSocket 协议（纯 K SHA-1 握手计算、Origin 白名单防跨站劫持、Masked/Unmasked 帧编解码、UTF-8 合法性与关闭码校验）。

## 1. WebSocket 握手与帧操作 API 参考

| 函数 | 签名 | 协议与安全规范 |
| :--- | :--- | :--- |
| `ws_accept_key` | `ws_accept_key(client_key, out&)` | 纯 K SHA-1 计算 `Base64(SHA1(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))` |
| `ws_upgrade_request_with_origin` | `ws_upgrade_request_with_origin(req, resp&, allowed_origin) -> bool` | 校验 `Upgrade: websocket`、`Connection: Upgrade`、`Sec-WebSocket-Key`（24B Base64）与严格 `Origin` 白名单，**防御 CSWSH 跨站 WebSocket 劫持** |
| `ws_upgrade_request` | `ws_upgrade_request(req, resp&) -> bool` | 无 Origin 校验的本地/内网升级快捷入口（公网浏览器场景请一律用 `with_origin`） |
| `ws_encode_frame` | `ws_encode_frame(opcode, payload, out&)` | 编码 RFC 6455 服务端帧（自动支持 7-bit / 16-bit / 64-bit 载荷长度） |
| `ws_encode_pong` / `ws_encode_close` | `ws_encode_close(code, out&)` | 生成标准 Pong 心跳回包与状态码 Close 帧（如 `1000` 正常关闭） |
| `ws_decode_frame_ex` / `ws_decode_frame` | `ws_decode_frame_ex(raw, max_bytes, fin&, masked&, op&, pay&) -> i64` | 零拷贝解帧，强制执行 `max_frame_bytes` 防大帧 OOM |
| `ws_recv_frame_ex` / `ws_recv_frame` / `ws_recv_client_frame` | `ws_recv_frame(sock, buf&, pay&) -> u8` | 服务端读客户端帧（`require_masked=true` 强制客户端掩码）与客户端读服务端帧；内置 `ws_is_valid_utf8` 与 `ws_is_valid_close_code` 校验 |
| `ws_send_text` | `ws_send_text(sock, text) -> bool` | 加锁串行写入文本帧，防止多线程并发向同一 socket 写交错帧导致协议损坏 |

## 2. 常用 Opcode 常量

| 常量 | 十六进制 | 含义 |
| :--- | :---: | :--- |
| `WS_OP_TEXT` | `0x01` | UTF-8 文本消息帧 |
| `WS_OP_BINARY` | `0x02` | 二进制消息帧 |
| `WS_OP_CLOSE` | `0x08` | 连接关闭控制帧 |
| `WS_OP_PING` | `0x09` | 心跳探测帧（收到后应回 `ws_encode_pong`） |
| `WS_OP_PONG` | `0x0A` | 心跳应答帧 |

## 3. 安全升级与帧循环配方

```k
if !kboot_realtime::ws_upgrade_request_with_origin(req, resp, "https://app.kense.ai") {
    return; // 拒绝非法 Origin 或缺失 Sec-WebSocket-Key
}
// 写出 101 Switching Protocols 后进入帧接收循环
var buf: u8[>..] = [];
var payload: u8[>..] = [];
loop {
    let op = kboot_realtime::ws_recv_frame(sock, buf, payload);
    if op == 0 || op == kboot_realtime::WS_OP_CLOSE { break; }
    if op == kboot_realtime::WS_OP_PING {
        var pong: u8[>..] = [];
        kboot_realtime::ws_encode_pong(payload[..], pong);
        let _ = kboot_realtime::ws_write_locked(sock, pong[..]);
    } else if op == kboot_realtime::WS_OP_TEXT {
        let _ = g_ws_hub.broadcast_text("room:1", payload[..]);
    }
}
```

- 下一篇：[kboot-realtime · WsHub 房间广播、PresenceRegistry 与 WakeHub](kboot-realtime-hub.html) · [kboot-realtime · 防注入 SSE 与纯 K Redis RESP](kboot-realtime-sse-redis.html)
- 教材配套：[第 6 章 · 实时协同与 Inertia.js v2](../tutorial/ch06-realtime-inertia.html)
