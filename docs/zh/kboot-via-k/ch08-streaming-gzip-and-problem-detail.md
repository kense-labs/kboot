# 第 8 章 · 流式 SSE / Chunked、RFC 1952 Gzip 与 RFC 9457 错误规范

把 20 MB 报表或大模型流式输出全量缓存在内存中再发首字节，会毁掉首字延迟（TTFB）并拉高 RSS；反过来，朴素地每 10 字节调一次 `write()` 又会撞上 TCP Nagle 算法、Linux 40 ms Delayed ACK 以及 Nginx 4 KiB 代理缓冲。本章剖析 KBoot 的流式帧传输、Gzip CPU/带宽权衡与 RFC 9457 机器可读错误。

---

## 8.1 TCP 刷新物理、`AsyncSseStream` 与 `AsyncChunkedStream`

向浏览器推送逐 Token 流时，网络栈存在两处常见卡顿：
1. **Nagle 与 Delayed ACK 冲突**：连接若连续写出多个小分段且尚未收到 ACK，Nagle 会强行攒满一个 MSS（`1,460 B`）或干等对端 40 ms 延迟确认定时器。KBoot 套接字禁用 Nagle（`TCP_NODELAY`），并将每条完整 SSE 事件（`id: ...\nevent: ...\ndata: ...\n\n`）拼进**单次 `net::write_async`**，确保单包直达；
2. **反向代理攒包**：`kboot_http::sse_begin_async`（`packages/kboot-http/kboot_http.k:6894`）自动发送 `Cache-Control: no-cache, no-transform`、`Connection: close` 与 `X-Accel-Buffering: no`，穿透 Nginx/Envoy 缓冲。

```k
@Get("/v1/agent/stream")
async fn kboot_routes::stream_tokens(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let origin = req.header("Origin");
    using var sse = await kboot_http::sse_begin_async(req.sock, origin, "https://app.example.com");
    if !sse.open { return; }
    resp.streamed = true;   // 通知 Reactor 跳过常规缓冲响应写出，杜绝双写！

    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"你好\"}", "evt-1");
    let _ = await kboot_http::sse_send_async(sse, "done",  "{}",                 "evt-2");
}
```

协议边界安全护栏：
- **防 CRLF 响应头注入**：`sse_begin_async` 强检 `!has_ctl_header_char(origin)` 后才回显 `Access-Control-Allow-Origin`；
- **防 SSE 事件帧注入**：`sse_send_async` 自动将 `data` 内嵌的 `\r`/`\n` 拆为多行 `data: <line>\n`，杜绝伪造 `event:` 帧；
- **HTTP/1.1 分块流（`AsyncChunkedStream`）**：`chunked_begin_async` / `chunked_write_async`（每次单系统调用写出 `<hex-len>\r\n<payload>\r\n`） / `chunked_finish_async`（`0\r\n\r\n`）。

---

## 8.2 RFC 1952 Gzip：CPU 周期 vs 带宽权衡与防 Zip-Bomb

DEFLATE 的 LZ77 哈希链匹配与哈夫曼编码每字节需耗 ~5–15 ns CPU。对 120 字节 JSON 或 PNG 图片强行压缩既烧 CPU，又会因 18 字节 RFC 1952 头尾元数据导致体积反增。`kboot_http::resp_compress_gzip`（`kboot_http.k:6849-6870`）在进入压缩前依次执行六道快速门禁：

| 门禁 | 精确规则 | 硬件 / 协议原因 |
| :--- | :--- | :--- |
| 1. `Accept-Encoding` | `req_accepts_gzip` 要求含 `gzip` 且拒收 `q=0`/`q=0.0`（放行 `q=0.1..0.9`） | 遵循 RFC 9110 §12.5.3 |
| 2. 状态码 | 跳过 `1xx`、`204`、`304` | 无响应体状态禁止写 `Content-Encoding` |
| 3. MIME 白名单 | 仅 `application/json`、`text/*`、`application/javascript`、`application/xml`、`image/svg+xml` | 避免在已压缩媒体文件上空烧 CPU |
| 4. 防二次压缩 | 已有 `Content-Encoding:` 则跳过 | 避免重复打包预压缩静态资源 |
| 5. 最小体积 | `plen < min_bytes`（默认 `512` B）不压缩 | 小负载省不下带宽却白付压缩周期 |
| 6. 防负压缩 | `gz.len >= plen` 时放弃压缩 | 保证发往网卡的字节数严格减少 |

生效后成对写入 `Content-Encoding: gzip` 与 `Vary: Accept-Encoding`（防 CDN 缓存污染）。入站解压 `kboot_http::gzip_decompress_safe`（`kboot_http.k:6873`）硬限 **16 MiB（`16,777,216` 字节）**，瞬间熔断 Gzip 内存炸弹。

---

## 8.3 RFC 9457 `ProblemDetail`（`resp_problem` 与 `resp_problem_domain_error`）

`kboot_http::resp_problem`（`kboot_http.k:7066`）与 `kboot_http::resp_problem_domain_error`（`kboot_http.k:7101`）统一输出 `application/problem+json`：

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

全部 `DomainError` 确定性映射至标准 HTTP 状态码（`422`/`401`/`403`/`404`/`409`/`429`/`503`），供网关、SDK 与前端表单统一消费。

---

下一章：**[第 9 章 · 分支预测器、`checkfree fn` 与 128B LUT 校验（`95.24M ops/s`） →](ch09-branchless-lut-validation-and-codec.md)**
