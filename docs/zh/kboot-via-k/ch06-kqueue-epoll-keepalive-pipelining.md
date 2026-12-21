# 第 6 章 · `kqueue`/`epoll` 事件循环、`carry` 流水线与百万 RPS 系统调用均摊

在万兆网卡与现代多核 CPU 上，KBoot 解析一笔完整 HTTP/1.1 请求仅需 **~53 纳秒**（`18.88M ops/s`），而单次用户态（Ring 3 / EL0）陷入内核态（Ring 0 / EL1）执行 `read()`/`write()` 系统调用的代价高达 **~200–500 纳秒**——是解析器本身的 4–10 倍。本章剖析 `PureReactor` 与 `read_request_async_ka` 如何通过流水线缓冲均摊内核陷阱开销，在 4 线程上跑出 **`1,007,024 rps`**。

---

## 6.1 系统调用特权级切换与百万 RPS 流水线均摊

每次 `read()`/`write()` 都要保存用户态寄存器、切换内核态、校验文件描述符表、获取内核套接字锁（`sk_lock`）、在内核 `sk_buff` 与用户态缓冲间拷贝字节再切回用户态。

当客户端在单条 Keep-Alive 连接上流水线发送 `N = 8` 笔请求时，`kboot_http::read_request_async_ka`（`packages/kboot-http/kboot_http.k:6768-6807`）每次 `net::read_async` 批量拉取最多 `8192` 字节进入持久的 `carry: u8[>..]` 缓冲并保留剩余字节——**8 笔请求共用 1 次 `read()` 系统调用**，将单请求内核陷入成本摊薄 8 倍！

Apple Silicon ARM64 实测（4 线程、32 连接、`pipeline = 8`）：
- Rust `axum 0.8 + tokio 1.54`：`622,392 rps`（P50 `404 µs` / P99 `556 µs`）
- **KBoot `kqueue/epoll`**：**`1,007,024 rps`**（P50 `246 µs` / P99 `377 µs` —— **快 1.62 倍**）

---

## 6.2 面向 L1 缓存的 512 连接 SoA 布局（`PureReactor`）

查看 `packages/kboot-http/kboot_http.k:196-216`：

```k
struct PureReactor {
    active: bool = false,
    listen_fd: i64 = -1,
    worker_id: i32 = 0,
    pool: u64 = 0,                      // 指向第 2 章 64B 填充的最小连接数池
    keepalive_timeout_ms: i64 = 30000,
    read_timeout_ms: i64 = 15000,
    peer_cnt: i32 = 0,
    peers: i64[512] = [-1; 512],        // 4 KiB 连续 fd 数组
    peer_active_ms: i64[512] = [0; 512],// 4 KiB 连续活跃时间戳数组
    peer_req_start_ms: i64[512] = [0; 512],
    peer_reqs: i32[512] = [0; 512],     // 2 KiB 连续请求计数数组
    evicted_cnt: i32 = 0,
    evicted_fds: i64[512] = [-1; 512],
}
```

为何采用 **Struct-of-Arrays（SoA）** 而非 `Peer[512]`？定期空闲超时扫描 512 个连接时，只需顺序读取 `peer_active_ms[0..peer_cnt]`（总计 `4 KiB` = 64 条缓存行），**每条 64 字节缓存行塞满 8 个时间戳**，完全不把 `peers`/`evicted_fds` 拖进 L1d 缓存！配合 `SO_REUSEPORT` 或 64B 填充最小连接数均衡，多核扩展无锁护航效应。

---

## 6.3 流水线帧边界、防 Slowloris 与防请求走私（`read_request_async_ka`）

```k
async fn read_request_async_ka(
    sock: i64, timeout_ms: i32, carry: u8[>..]&,
    req: Request&, keep_alive_out: bool&
) -> i32 {
    keep_alive_out = false;
    var hdr_end: i64 = -1;
    loop {
        let rel = find(carry[..], "\r\n\r\n");
        if rel >= 0 { hdr_end = rel; break; }
        if carry.len > 65536 { carry.clear(); return -1; }      // 64 KiB 请求头硬上限
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { return if carry.len == 0 && n == 0 { 0 } else { -1 }; }
    }
    var cl: i64 = 0;
    if !http_parse_raw_into_async_req_ka(carry[..], hdr_end, req, cl, keep_alive_out) {
        carry.clear();
        return -1;
    }
    if cl < 0 || cl > 4194304 { carry.clear(); return -1; }     // 4 MiB 请求体硬上限
    req.sock = sock;
    let body_start = hdr_end + 4;
    let total_need = body_start + cl;
    while carry.len < total_need {
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { carry.clear(); return -1; }
    }
    if cl > 0 { req_set_body(req, carry[body_start..total_need]); }
    if carry.len > total_need {
        var rem: u8[>..] = [];
        rem.append(carry[total_need..]);
        carry.clear();
        carry.append(rem[..]);
    } else {
        carry.clear();
    }
    return 1;
}
```

- **64 KiB 头上限 + `timeout_ms` 截止**：在分配业务对象前截断慢速攻击与超大头；
- **4 MiB 请求体上限**：在 `req_set_body` 分配 `body_ext_ptr` 之前拦截；
- **防 CL/TE 请求走私**：拒绝同时携带 `Transfer-Encoding` 与 `Content-Length` 或冲突重复 `Content-Length`；
- **精确区分空闲 EOF（返回 `0`）与半包中断（返回 `-1`）**。

---

## 6.4 Keep-Alive 优雅排空（`AsyncKeepAliveDrain.tla`）

收到 `SIGTERM` 时，`kboot_http::async_server_begin_drain(srv)` 原子置位 `draining`：监听套接字停止接新连接，在途请求执行完毕后响应头自动改为 `Connection: close\r\n` 通知对端关闭，随后 `AsyncPeerLease.dispose()` 递减 `active_conns`，直至归零后才关闭监听并执行 `@OnShutdown`（`NoPostDrainRequestStarted`、`InFlightCompletesWithClose`、`ZeroActiveOnShutdown`）。

---

下一章：**[第 7 章 · Prefix8 单指令路由匹配与编译期守卫管线 →](ch07-prefix8-routing-and-guards.md)**
