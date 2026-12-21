# Chapter 8 · Streaming SSE/Chunked, RFC 1952 Gzip & RFC 9457 `ProblemDetail`

Buffering a 20 MB CSV export or an AI token stream in RAM before flushing the first byte destroys Time-To-First-Byte (TTFB) and spikes RSS. Conversely, writing unbuffered 10-byte frames naively collides with TCP Nagle's algorithm, kernel Delayed ACK (40 ms stalls on Linux), and Nginx 4 KiB proxy buffers. This chapter examines KBoot's streaming wire protocols, RFC 1952 Gzip CPU/bandwidth trade-offs, and RFC 9457 error framing.

---

## 8.1 TCP Flush Physics, `AsyncSseStream` & `AsyncChunkedStream`

When streaming small LLM tokens over TCP:
1. **TCP Nagle + Delayed ACK interaction**: If a socket writes two tiny segments without reading an ACK, Nagle holds the second segment until either an MSS (`1,460 B`) accumulates or the peer's 40 ms Delayed ACK timer fires. KBoot sockets disable Nagle (`TCP_NODELAY`) and pack each complete SSE frame (`id: ...\nevent: ...\ndata: ...\n\n`) into **one `net::write_async` call** so every token flushes in one TCP packet.
2. **Reverse-proxy buffering**: Nginx and Envoy buffer upstream HTTP responses up to 4–8 KiB by default. `kboot_http::sse_begin_async` (`packages/kboot-http/kboot_http.k:6894`) explicitly writes `Cache-Control: no-cache, no-transform`, `Connection: close`, and `X-Accel-Buffering: no`.

```k
@Get("/v1/agent/stream")
async fn kboot_routes::stream_tokens(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let origin = req.header("Origin");
    using var sse = await kboot_http::sse_begin_async(req.sock, origin, "https://app.example.com");
    if !sse.open { return; }
    resp.streamed = true;   // Prevents reactor from emitting a second buffered response!

    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"Hello\"}", "evt-1");
    let _ = await kboot_http::sse_send_async(sse, "done",  "{}",                  "evt-2");
}
```

Security invariants enforced at the wire boundary:
- **CRLF Header Injection Guard**: `sse_begin_async` rejects any `Origin` containing control bytes (`!has_ctl_header_char(origin)`) before reflecting `Access-Control-Allow-Origin`.
- **SSE Event-Frame Injection Guard**: `sse_send_async` splits embedded `\r`/`\n` inside `data` into properly prefixed `data: <line>\n` lines so untrusted text can never inject a synthetic `event: admin` frame.
- **HTTP/1.1 Chunked Streaming (`AsyncChunkedStream`)**: `chunked_begin_async` writes `Transfer-Encoding: chunked\r\n\r\n`, each `chunked_write_async` packs `<hex-len>\r\n<bytes>\r\n` into one write syscall, and `chunked_finish_async` emits `0\r\n\r\n`.

---

## 8.2 RFC 1952 Gzip: CPU Cycles vs Wire Bandwidth & Zip-Bomb Defense

LZ77 hash-chain matching + Huffman encoding in DEFLATE consumes substantial CPU cycles (~5–15 ns/byte). Compressing a 120-byte JSON object or a PNG image burns CPU while actually **increasing** payload size due to the 18-byte RFC 1952 header + CRC32/ISIZE trailer.

`kboot_http::resp_compress_gzip` (`kboot_http.k:6849-6870`) gates compression behind six fast checks before touching DEFLATE:

| Gate | Exact Rule | Hardware / Protocol Reason |
| :--- | :--- | :--- |
| 1. `Accept-Encoding` | `req_accepts_gzip` requires `gzip` and rejects `gzip;q=0` / `q=0.0` (allows `q=0.1..0.9`) | RFC 9110 §12.5.3 compliance |
| 2. Status code | Skips `1xx`, `204`, `304` | Bodyless statuses forbid `Content-Encoding` |
| 3. MIME type | Only `application/json`, `text/*`, `application/javascript`, `application/xml`, `image/svg+xml` | Zero wasted CPU on pre-compressed binary media |
| 4. Double-encoding | Skips if `Content-Encoding:` already present | Prevents double-compressing pre-gzipped static assets |
| 5. Minimum floor | Skips if `plen < min_bytes` (default `512` B) | Avoids paying DEFLATE CPU + 18B framing on tiny payloads |
| 6. Non-expansion | Skips if `gz.len >= plen` | Guarantees wire bytes strictly shrink |

When applied, KBoot sets both `Content-Encoding: gzip` and `Vary: Accept-Encoding` (preventing CDN cache poisoning). On inbound decompression, `kboot_http::gzip_decompress_safe(src, max_output, out)` (`kboot_http.k:6873`) caps output at **16 MiB (`16,777,216` bytes)**—aborting 10 KB-to-10 GB zip bombs before they touch virtual memory limits.

---

## 8.3 RFC 9457 `ProblemDetail` (`resp_problem` & `resp_problem_domain_error`)

`kboot_http::resp_problem` (`kboot_http.k:7066`) and `kboot_http::resp_problem_domain_error` (`kboot_http.k:7101`) serialize every framework and domain failure into `Content-Type: application/problem+json` using `problem_json_escape` (`kboot_http.k:7045`) with zero reflection:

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

Deterministic status mapping (`ERR_VALIDATION` -> `422`, `ERR_UNAUTHORIZED` -> `401`, `ERR_FORBIDDEN` -> `403`, `ERR_NOT_FOUND` -> `404`, `ERR_CONFLICT`/`ERR_CONCURRENCY` -> `409`, `ERR_RATE_LIMITED` -> `429`, `ERR_INFRA` -> `503`) lets API gateways, SDKs, and front-end forms handle errors uniformly.

---

Next: **[Chapter 9 · Branch Prediction, `checkfree fn` & 128B LUT Validation (`95.24M ops/s`) →](ch09-branchless-lut-validation-and-codec.md)**
