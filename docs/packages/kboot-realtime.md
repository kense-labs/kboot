# `kboot-realtime`: RFC 6455 WebSocket Handshake, Framing & CSWSH Guard

> **Package**: `packages/kboot-realtime/kboot_realtime.k` (1,217 LOC, 100% Pure K)  
> **Role**: Zero-dependency RFC 6455 WebSocket protocol stack — Pure-K SHA-1 accept key, Origin-checked upgrades preventing Cross-Site WebSocket Hijacking (CSWSH), frame codecs, and UTF-8 / close-code validation.

## 1. WebSocket Protocol API Reference

| Function | Signature | Protocol Guarantee |
| :--- | :--- | :--- |
| `ws_accept_key` | `ws_accept_key(client_key, out&)` | Pure-K SHA-1 + Base64 handshake key |
| `ws_upgrade_request_with_origin` | `ws_upgrade_request_with_origin(req, resp&, allowed_origin) -> bool` | Verifies RFC 6455 headers + strict `Origin` allowlist (prevents CSWSH) |
| `ws_encode_frame` / `ws_encode_pong` / `ws_encode_close` | `ws_encode_frame(op, payload, out&)` | Encodes 7/16/64-bit length frames and control frames |
| `ws_decode_frame_ex` | `ws_decode_frame_ex(raw, max_bytes, fin&, masked&, op&, pay&) -> i64` | Enforces `max_frame_bytes` anti-OOM cap |
| `ws_recv_frame` / `ws_recv_client_frame` | `ws_recv_frame(sock, buf&, pay&) -> u8` | Validates client masking, UTF-8 text frames, and RFC 6455 close codes |
| `ws_send_text` / `ws_write_locked` | `ws_send_text(sock, text) -> bool` | Per-socket locked writes prevent interleaved frames across threads |

Opcodes: `WS_OP_TEXT (0x01)`, `WS_OP_BINARY (0x02)`, `WS_OP_CLOSE (0x08)`, `WS_OP_PING (0x09)`, `WS_OP_PONG (0x0A)`.

- Next: [WsHub, Presence & WakeHub](kboot-realtime-hub.html) · [Safe SSE & Pure-K Redis](kboot-realtime-sse-redis.html)
