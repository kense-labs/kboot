# 第 8 章 · 流式 SSE / Chunked、RFC 1952 Gzip 与 RFC 9457 错误规范

把 20 MB 报表或大模型逐字流全量缓存在内存中再发首字节，会毁掉首字延迟（TTFB）并拉高 RSS；但反过来，朴素地每 10 字节调一次 `write()` 又会撞上 **TCP Nagle 算法**、**Linux 40 ms Delayed ACK 停顿**与 **Nginx 4 KiB 代理缓冲**。本章剖析 KBoot 的单系统调用流式帧传输、RFC 1952 Gzip 二进制帧与 CPU 权衡，以及 RFC 9457 错误规范。

---

## 8.1 TCP Nagle + 40 ms Delayed-ACK 停顿 vs 单系统调用 SSE 封装

观察在默认 TCP 套接字上，分两次 `write()` 写出 `"event: token\n"` 与 `"data: hi\n\n"` 时的真实网络时序：

```
t = 0.0 ms   服务端 write("event: token\n")   -> 网卡发出 13 字节分段 #1
t = 0.05 ms  服务端 write("data: hi\n\n")      -> Nagle 扣留分段 #2（因前包未确认且未凑满 1460B MSS！）
t = 0.2 ms   客户端收到分段 #1                  -> 内核 Delayed ACK 最多等待 40 ms 期盼捎带响应
t = 40.2 ms  客户端 40 ms 定时器超时发出 ACK    -> 服务端终于吐出分段 #2！
```

一次无意的拆分写出就能把 0.2 ms 内网传输拖成 **40.2 ms 停顿（慢 200 倍）**，将流式输出硬生生锁死在 25 token/s！

KBoot 同时打通内核与代理两层瓶颈：
1. **整帧打包单系统调用**：`kboot_http::sse_send_async` 把完整 SSE 事件（`id: ...\nevent: ...\ndata: ...\n\n`）拼进一块连续缓冲，配合 `TCP_NODELAY` 以**单次 `net::write_async`** 直发网卡；
2. **穿透反向代理缓冲**：`kboot_http::sse_begin_async`（`packages/kboot-http/kboot_http.k:6894`）自动发送 `Cache-Control: no-cache, no-transform`、`Connection: close` 与 `X-Accel-Buffering: no`。

```k
@Get("/v1/agent/stream")
async fn kboot_routes::stream_tokens(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let origin = req.header("Origin");
    using var sse = await kboot_http::sse_begin_async(req.sock, origin, "https://app.example.com");
    if !sse.open { return; }
    resp.streamed = true;   // 通知 Reactor 跳过常规缓冲响应写出，杜绝同一套接字双写！

    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"你好\"}", "evt-1");
    let _ = await kboot_http::sse_send_async(sse, "done",  "{}",                 "evt-2");
}
```

### 线协议安全护栏与 `AsyncChunkedStream`
- **防 CRLF 响应头注入**：`sse_begin_async` 强检 `!has_ctl_header_char(origin)` 并核验白名单后才回显 `Access-Control-Allow-Origin`；
- **防 SSE 事件帧注入**：`data` 内嵌的 `\r`/`\n` 自动拆分为多行 `data: <line>\n`，阻断伪造 `event:` 帧；
- **HTTP/1.1 分块流（`AsyncChunkedStream`）**：
  ```k
  using var cs = await kboot_http::chunked_begin_async(req.sock, 200, "application/x-ndjson");
  if !cs.open { return; }
  resp.streamed = true;
  let _ = await kboot_http::chunked_write_async(cs, "{\"row\":1}\n");   // 单系统调用写出 "a\r\n{\"row\":1}\n\r\n"
  let _ = await kboot_http::chunked_end_async(cs);                      // 写出终止帧 "0\r\n\r\n"
  ```

---

## 8.2 RFC 1952 Gzip 二进制帧、CPU 成本与防 Zip-Bomb

RFC 1952 Gzip 在原始 DEFLATE 比特流前后封装 **18 字节固定元数据**：

```
┌──────────────────────────────────────────────────────────────────────┐
│ [1F 8B] ID | [08] CM=DEFLATE | [00] FLG | [00 00 00 00] MTIME        │  10 字节头
│ [00] XFL   | [FF] OS=unknown                                         │
├──────────────────────────────────────────────────────────────────────┤
│ <RFC 1951 DEFLATE LZ77 + 哈夫曼压缩比特流>                             │  变长负载
├──────────────────────────────────────────────────────────────────────┤
│ [u32_le CRC32] | [u32_le ISIZE (明文长度 mod 2^32)]                   │  8 字节尾
└──────────────────────────────────────────────────────────────────────┘
```

LZ77 哈希链压缩每字节耗费 ~5–15 ns CPU，因此 `kboot_http::resp_compress_gzip`（`kboot_http.k:6849-6870`）在压缩前设置六道快速门禁：

| 门禁 | 精确规则 | 硬件 / 协议原因 |
| :--- | :--- | :--- |
| 1. `Accept-Encoding` | `req_accepts_gzip` 要求含 `gzip` 且拒收 `q=0`/`q=0.0`（放行 `q=0.1..0.9`） | 遵循 RFC 9110 §12.5.3 |
| 2. 状态码 | 跳过 `1xx`、`204`、`304` | 无体状态禁止携带 `Content-Encoding` |
| 3. MIME 白名单 | 仅 `application/json`、`text/*`、`application/javascript`、`application/xml`、`image/svg+xml` | 避免在已压缩媒体文件上空烧 CPU |
| 4. 防二次压缩 | 已有 `Content-Encoding:` 则跳过 | 避免重复压缩预压缩静态资源 |
| 5. 最小体积 | `plen < min_bytes`（默认 `512` B）不压缩 | 小负载压缩收益不及 CPU 与 18B 帧头开销 |
| 6. 防负压缩 | `gz.len >= plen` 时放弃压缩 | 保证发出字节严格缩小 |

生效后成对写入 `Content-Encoding: gzip` 与 `Vary: Accept-Encoding`；入站解压 `kboot_http::gzip_decompress_safe`（`kboot_http.k:6873`）硬限 **16 MiB（`16,777,216` 字节）**，瞬间熔断 Gzip 内存炸弹。

---

## 8.3 RFC 9457 `ProblemDetail`（`resp_problem` 与 `resp_problem_domain_error`）

`kboot_http::resp_problem`（`kboot_http.k:7066`）与 `kboot_http::resp_problem_domain_error`（`kboot_http.k:7101`）通过单遍 `problem_json_escape`（`kboot_http.k:7045`）统一输出 `application/problem+json`：

```json
{
  "type": "https://kboot.dev/problems/validation_failed",
  "title": "Validation Failed",
  "status": 422,
  "detail": "2 field(s) failed validation",
  "instance": "/v1/orders",
  "traceId": "4bf92f3577b34da6a3ce929d0e0e4736",
  "errors": [
    { "field": "customerEmail", "code": "email", "message": "must be a valid email address" }
  ]
}
```

全部 `DomainError` 确定性映射至标准 HTTP 状态码（`422`/`401`/`403`/`404`/`409`/`429`/`503`），供网关、SDK 与前端统一消费。

---

下一章：**[第 9 章 · 分支预测器、`checkfree fn` 与 128B LUT 校验（`95.24M ops/s`） →](ch09-branchless-lut-validation-and-codec.md)**
