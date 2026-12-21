# `kboot-http`：512 并发 Keep-Alive Reactor、流式 Chunked 解码与内置客户端

> **源码位置**：`packages/kboot-http/kboot_http.k`（L144–L953, L2295–L2843, L3011–L3572）  
> **核心职责**：用 100% Pure K 实现生产级非阻塞 I/O 多路复用服务器（单工作线程支持 512 并发 Keep-Alive 连接、HTTP/1.1 流水线、空闲/慢读超时驱逐、Chunked 解码、SSE 推送）以及零依赖 HTTP/1.1 客户端 `client_request`。

## 1. PureReactor 架构与连接生命周期

`PureReactor` 在 macOS/Linux 上直接通过底层 `poll`/`kqueue` 系统原语驱动非阻塞 TCP 连接池：

- **连接上限**：单 Reactor 实例原生托管高达 **512 个并发长连接**（`reactor_active_conns(rh)` 实时可观测）。
- **多线程池协作**：通过 `pool_create_raw(total_workers)` + `reactor_attach_pool_raw(listen_fd, pool, worker_id)` 在多个 OS 线程间平滑分摊 `accept()`，内置公平接管与防惊群锁（`shared_accept_lock_ptr`）。
- **抗 Slowloris 慢速攻击**：分别提供 `reactor_set_keepalive_timeout(rh, ms)`（空闲连接驱逐）与 `reactor_set_read_timeout(rh, ms)`（半包头/体慢读超时驱逐），超时 fd 自动通过 `reactor_take_evicted` 回收清理。
- **HTTP/1.1 流水线与 100-Continue**：`serve_step_pipe_ex` 在单个复用的 `read_buf` 与 `wire_buf` 上连续解析同连接上的多个流水线请求，且按需发送 `100 Continue` 并严守 `keepalive_max_requests` 上限。

## 2. 核心 Reactor 与客户端 API 参考

| 分类 | 函数 | 签名 | 说明 |
| :--- | :--- | :--- | :--- |
| **Reactor 管理** | `reactor_open_raw` / `reactor_attach_pool_raw` | `reactor_open_raw(host, port, reuse_port) -> u64` | 打开监听套接字或绑定至多线程共享监听池 |
| **超时与驱逐** | `reactor_set_keepalive_timeout` / `reactor_set_read_timeout` | `reactor_set_keepalive_timeout(rh, timeout_ms)` | 防连接泄漏与 Slowloris 慢读耗尽 |
| **事件轮询** | `reactor_wait_raw` / `reactor_stop_accept` / `reactor_close` | `reactor_wait_raw(rh, timeout_ms, out_fds&, max_out) -> i32` | 等待就绪连接；优雅停机先 `reactor_stop_accept` 再排干连接 |
| **单连接服务** | `serve_one<Handler>` / `serve_connection<Handler>` | `serve_one(peer, scfg) { req, resp => ... }` | 测试或轻量 TCP 连接直连处理（`packages/kboot/tests/test_kboot.k` 常用） |
| **流式 SSE** | `sse_begin` / `sse_send` / `sse_keepalive` | `sse_send(sock, event_name, data) -> bool` | 启用 `text/event-stream` 长连接并防换行注入推送事件 |
| **异步 SSE 与 Chunked RAII** | `sse_begin_async` / `sse_send_async` & `chunked_begin_async` / `chunked_write_async` / `chunked_end_async` | `using var ch = await chunked_begin_async(sock);` | 非阻塞 `AsyncSseStream`（多行防注入帧）与 `AsyncChunkedStream`（`using` 离开作用域自动发送 `0\r\n\r\n` 终结块） |
| **异步 Keep-Alive** | `read_request_async_ka` / `write_response_async_ka` | `read_request_async_ka(sock, timeout_ms, carry&, req&, keep_alive_out&) -> i32` | 非阻塞 HTTP/1.1 长连接复用、流水线残余缓冲、`HEAD` 空体与优雅停机 `Connection: close`（经 `AsyncKeepAliveDrain.tla` 验证） |
| **RFC 1952 HTTP Gzip** | `req_accepts_gzip` / `resp_compress_gzip` / `gzip_decompress_safe` | `resp_compress_gzip(req, resp&, min_bytes=512, level=6) -> bool` | 纯 K RFC 1952 响应压缩，支持 `Accept-Encoding` 协商与 `gzip;q=0` 禁用、自动附加 `Content-Encoding: gzip` 与 `Vary: Accept-Encoding`、负压缩保护以及 16 MiB 防压缩炸弹解压（通过 `KBOOT_GZIP_ENABLED` 控制） |
| **RFC 9457 ProblemDetail 与内容协商** | `resp_problem` / `resp_problem_domain_error` / `req_accepts_media` / `req_prefers_json` | `resp_problem_domain_error(resp&, req, err)` | 业界标准 `application/problem+json` 错误体（含 `type`/`title`/`status`/`detail`/`instance`/`trace_id`）及支持 `;q=0` 的 HTTP `Accept` 媒体类型协商 |
| **内置 HTTP 客户端** | `client_request` / `client_call_async` | `client_call_async(call: AsyncHttpCall) -> AsyncResponse` | 100% 纯 K 同步/无借用异步 HTTP/1.1 客户端（支持 `tasks::join2`/`tasks::timeout` 与 Chunked 解码） |

## 3. `ServerConfig` 调优参数

```k
struct ServerConfig {
    max_body_bytes: i64 = 1048576,      // 默认单请求体上限 1 MB（防大包 OOM）
    keepalive_enabled: bool = true,
    keepalive_timeout_ms: i32 = 15000,  // 空闲 Keep-Alive 超时
    keepalive_max_requests: i32 = 1000, // 单连接最大复用请求数
    cors_allow_origins: u8[..255] = "",
    trust_proxy: bool = false,          // 仅在受信任反代后方启用 X-Forwarded-For
    // ...
}
```

## 4. 真实 TCP 端到端测试范式（`serve_one` + `client_request`）

```k
let listener = net::listen_tcp("127.0.0.1", 0);
assert(listener > 0);
defer net::close(listener);
let port = net::local_port(listener);

let c = net::connect_tcp("127.0.0.1", port, 1000);
let p = net::accept(listener, 1000);
assert(c > 0 && p > 0);
defer net::close(c);
defer net::close(p);

assert(net::write_all(c, "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"));
kboot_http::serve_one(p, kboot::server_config(app)) { req, resp =>
    kboot::handle_health(app, resp);
}
```

- 上一篇：[kboot-http · 14 装饰器与 Prefix8 路由](kboot-http.html)
- 下一篇：[kboot-http · @Throttle、CORS 与 OpenAPI 3.1](kboot-http-middleware.html)
