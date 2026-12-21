# Chapter 6 · `kqueue`/`epoll` Reactor, Pipelined `carry` & 1M RPS Syscall Amortization

On a gigabit or 10GbE NIC, parsing an HTTP/1.1 request in KBoot takes **~53 nanoseconds** (`18.88M ops/s`), whereas crossing the CPU privilege boundary from user mode (Ring 3 / EL0) into the OS kernel (Ring 0 / EL1) for a single `read()` or `write()` syscall costs **~200–500 nanoseconds**—four to ten times slower than the parser itself. This chapter explains how KBoot's `PureReactor` and pipelined `read_request_async_ka` amortize kernel syscalls to reach **`1,007,024 rps`** on 4 threads.

---

## 6.1 Syscall Privilege Boundary Physics & 1M RPS Pipelining

Every `read()`/`write()` syscall saves user registers, transitions to kernel mode, validates the file descriptor table, acquires the kernel socket lock (`sk_lock`), copies bytes between kernel `sk_buff` ring buffers and user space, and returns to user space.

When a client pipelines `N = 8` HTTP/1.1 requests over one Keep-Alive TCP connection:
- **Naive unbuffered parser** (`read(1 byte)` or discarding trailing bytes): forces 8+ kernel `read()` traps per batch and corrupts pipelined frames.
- **KBoot `read_request_async_ka`** (`packages/kboot-http/kboot_http.k:6768-6807`): reads up to `8192` bytes per `net::read_async` into a persistent per-connection `carry: u8[>..]` buffer and preserves trailing bytes for subsequent requests. All 8 requests arrive in **1 `read()` syscall**, slashing per-request kernel trap cost by 8x!

Measured head-to-head on Apple Silicon ARM64 (4 threads, 32 connections, `pipeline = 8`):
- Rust `axum 0.8 + tokio 1.54`: `622,392 rps` (`404 µs` P50 / `556 µs` P99)
- **KBoot `kqueue/epoll`**: **`1,007,024 rps`** (`246 µs` P50 / `377 µs` P99 — **1.62x faster**)

---

## 6.2 `PureReactor` Struct-of-Arrays (SoA) Layout for 512 Peers

Inspect `kboot_http::PureReactor` (`packages/kboot-http/kboot_http.k:196-216`):

```k
struct PureReactor {
    active: bool = false,
    listen_fd: i64 = -1,
    local_port: i32 = 0,
    shared_listen: bool = false,
    worker_id: i32 = 0,
    pool: u64 = 0,                      // Points to 64B-padded least-connections pool (Ch 2)
    keepalive_timeout_ms: i64 = 30000,
    read_timeout_ms: i64 = 15000,
    peer_cnt: i32 = 0,
    peers: i64[512] = [-1; 512],        // 4 KiB contiguous fd array
    peer_active_ms: i64[512] = [0; 512],// 4 KiB contiguous idle timestamp array
    peer_req_start_ms: i64[512] = [0; 512],
    peer_reqs: i32[512] = [0; 512],     // 2 KiB contiguous request-count array
    evicted_cnt: i32 = 0,
    evicted_fds: i64[512] = [-1; 512],
}
```

Why **Struct-of-Arrays (SoA)** (`peer_active_ms[512]`) instead of Array-of-Structs (`Peer[512]`)?
When the periodic idle-timeout sweep checks all 512 sockets against `now_ms - keepalive_timeout_ms`, it reads **only** `peer_active_ms[0..peer_cnt]` — `512 × 8 B = 4 KiB` (64 cache lines), packing **8 timestamps per 64-byte cache line** without pulling `peers`, `peer_reqs`, or `evicted_fds` into L1d! Combined with `SO_REUSEPORT` (or the 64-byte-padded least-connections `pool_create_raw` under shared listen), multi-core workers scale linearly without lock convoys.

---

## 6.3 Pipelined Framing, Slowloris Caps & Smuggling Defense (`read_request_async_ka`)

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
        if carry.len > 65536 { carry.clear(); return -1; }      // 64 KiB header cap
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { return if carry.len == 0 && n == 0 { 0 } else { -1 }; }
    }
    var cl: i64 = 0;
    if !http_parse_raw_into_async_req_ka(carry[..], hdr_end, req, cl, keep_alive_out) {
        carry.clear();
        return -1;
    }
    if cl < 0 || cl > 4194304 { carry.clear(); return -1; }     // 4 MiB body cap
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

Protocol hardening enforced at the byte boundary:
- **64 KiB header cap & `timeout_ms` deadline**: Terminates Slowloris trickle attacks and header floods before allocating request structs.
- **4 MiB body cap**: Checked before `req_set_body` can trigger `ffi::alloc` on `body_ext_ptr`.
- **CL/TE smuggling rejection**: `http_parse_raw_into_async_req_ka` rejects conflicting `Transfer-Encoding` + `Content-Length` headers and differing duplicate `Content-Length` headers.
- **Clean EOF vs truncated request**: Returns `0` only on clean idle EOF (`carry.len == 0 && n == 0`); any mid-request peer disconnect returns `-1`.

---

## 6.4 Graceful Keep-Alive Drain (`AsyncKeepAliveDrain.tla`)

On `SIGTERM`, `kboot_http::async_server_begin_drain(srv)` flips the atomic `draining` word in `AsyncServerHandle` (`kboot_http.k:6587`):
1. Listener stops accepting new TCP connections (`AsyncServerShutdownDrain.tla`).
2. Active Keep-Alive connections finish their currently executing request, emit `Connection: close\r\n` via `write_response_async_ka`, exit the loop, and decrement `active_conns` inside `AsyncPeerLease.dispose()`.
3. `task_scope()` drains `active_conns` to `0` before closing the listener and invoking `@OnShutdown` hooks (`NoPostDrainRequestStarted`, `InFlightCompletesWithClose`, `ZeroActiveOnShutdown`).

---

Next: **[Chapter 7 · Prefix8 Single-Instruction Routing & Compile-Time Guard Pipelines →](ch07-prefix8-routing-and-guards.md)**
