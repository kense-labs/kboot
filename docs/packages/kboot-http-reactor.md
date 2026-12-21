# `kboot-http`: 512-Peer Keep-Alive Reactor, Chunked Streaming & HTTP Client

> **Source**: `packages/kboot-http/kboot_http.k` (L144–L953, L2295–L2843, L3011–L3572)  
> **Role**: 100% Pure-K non-blocking I/O reactor managing up to 512 Keep-Alive peers per worker thread with Slowloris eviction, HTTP/1.1 pipelining, SSE streaming, and a built-in pure-K HTTP/1.1 client.

## 1. Reactor, SSE & Client API Reference

| Group | Functions | Capabilities |
| :--- | :--- | :--- |
| **Reactor Pool** | `reactor_open_raw`, `pool_create_raw`, `reactor_attach_pool_raw`, `reactor_wait_raw`, `reactor_stop_accept`, `reactor_close` | Multi-threaded shared-listen pool with fair accept coordination |
| **Timeout Protection** | `reactor_set_keepalive_timeout`, `reactor_set_read_timeout`, `reactor_take_evicted` | Evicts idle Keep-Alive sockets and Slowloris partial readers |
| **Connection Serving** | `serve_step_pipe_ex`, `serve_connection`, `serve_one` | Reusable read/wire buffers, `100 Continue`, and `keepalive_max_requests` cap |
| **SSE Streaming** | `sse_begin`, `sse_send`, `sse_keepalive` | Safe `text/event-stream` headers and CRLF-sanitized event frames |
| **Async SSE & Chunked RAII** | `sse_begin_async` / `sse_send_async` / `sse_keepalive_async` & `chunked_begin_async` / `chunked_write_async` / `chunked_end_async` | Non-blocking `AsyncSseStream` (multi-line CRLF-safe framing) & `AsyncChunkedStream` (`using` RAII auto-sends `0\r\n\r\n` on scope drop) |
| **Async Keep-Alive** | `read_request_async_ka`, `write_response_async_ka`, `http_serialize_async_response_opts` | Non-blocking HTTP/1.1 Keep-Alive reuse with pipelined carry buffer, `HEAD` suppression & graceful drain (`AsyncKeepAliveDrain.tla`) |
| **RFC 1952 HTTP Gzip** | `req_accepts_gzip`, `resp_compress_gzip`, `gzip_decompress_safe` | Automatic `Accept-Encoding: gzip` negotiation (respecting `gzip;q=0`), `Content-Encoding: gzip` + `Vary: Accept-Encoding`, never-inflate guard, and 16 MiB zip-bomb capped decompression (`KBOOT_GZIP_ENABLED`) |
| **RFC 9457 ProblemDetail & Content Negotiation** | `resp_problem`, `resp_problem_domain_error`, `req_accepts_media`, `req_prefers_json` | Standard `application/problem+json` error payloads (`type`/`title`/`status`/`detail`/`instance`/`trace_id`) and `Accept` header negotiation (`;q=0` aware) |
| **Built-In Client** | `client_request` / `client_call_async` | Pure-K HTTP/1.1 sync & borrow-free async client with automatic `Content-Length` and chunked transfer decoding |

## 2. `ServerConfig` Tuning Defaults

`max_body_bytes = 1048576` (1 MB), `keepalive_enabled = true`, `keepalive_timeout_ms = 15000`, `keepalive_max_requests = 1000`, `trust_proxy = false`. Adjust cleanly via `kboot::AppSettings::with_keepalive` / `with_trust_proxy`.

- Previous: [Routing & Decorators](kboot-http.html) · Next: [@Throttle, CORS & OpenAPI 3.1](kboot-http-middleware.html)
