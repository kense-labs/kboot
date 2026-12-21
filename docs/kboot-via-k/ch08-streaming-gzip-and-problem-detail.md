# Chapter 8 · Streaming SSE/Chunked, RFC 1952 Gzip & RFC 9457 `ProblemDetail`

Buffering a 20 MB CSV export or a live LLM token stream in RAM before writing the first byte destroys Time-To-First-Byte (TTFB) and spikes RSS. Conversely, calling `write()` naively with 10-byte slices collides with **TCP Nagle's algorithm**, **40 ms kernel Delayed ACK stalls**, and **Nginx 4 KiB proxy buffers**. This chapter examines KBoot's wire-level streaming primitives, RFC 1952 Gzip binary framing and CPU trade-offs, and RFC 9457 error serialization.

---

## 8.1 TCP Nagle + 40 ms Delayed-ACK Stall vs Single-Syscall SSE Framing

Observe what happens on Linux when a naive SSE server writes `"event: token\n"` in one `write()` call and `"data: hi\n\n"` in a second `write()` call on a default TCP socket:

```
t = 0.0 ms   Server write("event: token\n")   -> NIC sends 13-byte segment #1
t = 0.05 ms  Server write("data: hi\n\n")      -> Nagle holds segment #2 (unacked segment #1 < 1460B MSS!)
t = 0.2 ms   Client receives segment #1        -> Kernel Delayed ACK waits up to 40 ms hoping for reply data
t = 40.2 ms  Client Delayed ACK timer expires  -> ACK arrives -> Server finally flushes segment #2!
```

A single split write turns a 0.2 ms LAN transfer into a **40.2 ms stall (200x slower)**—throttling an LLM token stream to 25 tokens/sec!

KBoot eliminates both kernel and proxy stalls:
1. **Single-buffer frame packing**: `kboot_http::sse_send_async` builds the entire SSE frame (`id: ...\nevent: ...\ndata: ...\n\n`) in one contiguous buffer and flushes it with **1 `net::write_async` syscall** over `TCP_NODELAY` sockets.
2. **Proxy buffer bypass**: `kboot_http::sse_begin_async` (`packages/kboot-http/kboot_http.k:6894`) emits `Cache-Control: no-cache, no-transform`, `Connection: close`, and `X-Accel-Buffering: no`.

```k
@Get("/v1/agent/stream")
async fn kboot_routes::stream_tokens(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let origin = req.header("Origin");
    using var sse = await kboot_http::sse_begin_async(req.sock, origin, "https://app.example.com");
    if !sse.open { return; }
    resp.streamed = true;   // Tells reactor NOT to write a second buffered HTTP response!

    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"Hello\"}", "evt-1");
    let _ = await kboot_http::sse_send_async(sse, "done",  "{}",                  "evt-2");
}
```

### Wire Security & `AsyncChunkedStream`
- **CRLF Header-Injection Guard**: `sse_begin_async` verifies `!has_ctl_header_char(origin)` (`\r`, `\n`, `\0` rejected) and exact allowlist membership before emitting `Access-Control-Allow-Origin`.
- **SSE Frame-Injection Guard**: Embedded `\r`/`\n` inside `data` are split into properly prefixed `data: <line>\n` lines so untrusted user text cannot forge a synthetic `event:` frame.
- **HTTP/1.1 Chunked Transfer-Encoding (`AsyncChunkedStream`)**:
  ```k
  using var cs = await kboot_http::chunked_begin_async(req.sock, 200, "application/x-ndjson");
  if !cs.open { return; }
  resp.streamed = true;
  let _ = await kboot_http::chunked_write_async(cs, "{\"row\":1}\n");   // Writes "a\r\n{\"row\":1}\n\r\n" in 1 syscall
  let _ = await kboot_http::chunked_end_async(cs);                      // Writes terminal "0\r\n\r\n"
  ```

---

## 8.2 RFC 1952 Gzip Binary Framing, CPU Cost & Zip-Bomb Defense

An RFC 1952 Gzip stream adds **18 fixed framing bytes** around raw DEFLATE bits:

```
┌──────────────────────────────────────────────────────────────────────┐
│ [1F 8B] ID | [08] CM=DEFLATE | [00] FLG | [00 00 00 00] MTIME        │  10-byte Header
│ [00] XFL   | [FF] OS=unknown                                         │
├──────────────────────────────────────────────────────────────────────┤
│ <RFC 1951 DEFLATE LZ77 + Huffman Compressed Bitstream>               │  Variable payload
├──────────────────────────────────────────────────────────────────────┤
│ [u32_le CRC32] | [u32_le ISIZE (uncompressed length mod 2^32)]       │  8-byte Trailer
└──────────────────────────────────────────────────────────────────────┘
```

Because LZ77 hash-chain compression costs ~5–15 ns/byte of CPU and adds 18 bytes of framing, `kboot_http::resp_compress_gzip` (`kboot_http.k:6849-6870`) applies six short-circuit gates before touching DEFLATE:

| Gate | Exact Rule | Hardware / Protocol Reason |
| :--- | :--- | :--- |
| 1. `Accept-Encoding` | `req_accepts_gzip` requires `gzip`, rejects `gzip;q=0`/`q=0.0`, honors `q=0.1..0.9` | RFC 9110 §12.5.3 compliance |
| 2. Status code | Skips `1xx`, `204`, `304` | Bodyless statuses forbid `Content-Encoding` |
| 3. MIME type | Only `application/json`, `text/*`, `application/javascript`, `application/xml`, `image/svg+xml` | Zero wasted CPU on already-compressed PNG/JPEG/WOFF2/MP4 |
| 4. Double-encoding | Skips if `Content-Encoding:` already present | Prevents double-gzipping pre-compressed static assets |
| 5. Size floor | Skips if `plen < min_bytes` (default `512` B) | Avoids paying DEFLATE CPU + 18B framing on tiny replies |
| 6. Non-expansion | Skips if `gz.len >= plen` | Guarantees output strictly shrinks |

When applied, KBoot sets **both** `Content-Encoding: gzip` and `Vary: Accept-Encoding`. On inbound decompression, `kboot_http::gzip_decompress_safe(src, max_output, out)` (`kboot_http.k:6873`) caps output at **16 MiB (`16,777,216` bytes)**—defaulting to `1 MiB` when `max_output <= 0`—so a 10 KB zip bomb expanding to 10 GB of zeros aborts before touching virtual memory limits.

---

## 8.3 RFC 9457 `ProblemDetail` (`resp_problem` & `resp_problem_domain_error`)

`kboot_http::resp_problem` (`kboot_http.k:7066`) and `kboot_http::resp_problem_domain_error` (`kboot_http.k:7101`) serialize every framework and domain failure into `Content-Type: application/problem+json` using single-pass `problem_json_escape` (`kboot_http.k:7045`):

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

Deterministic status mapping (`ERR_VALIDATION` -> `422`, `ERR_UNAUTHORIZED` -> `401`, `ERR_FORBIDDEN` -> `403`, `ERR_NOT_FOUND` -> `404`, `ERR_CONFLICT`/`ERR_CONCURRENCY` -> `409`, `ERR_RATE_LIMITED` -> `429`, `ERR_INFRA` -> `503`) lets API gateways, SDKs, and UI forms parse errors uniformly without scraping message strings.

---

Next: **[Chapter 9 · Branch Prediction, `checkfree fn` & 128B LUT Validation (`95.24M ops/s`) →](ch09-branchless-lut-validation-and-codec.md)**
