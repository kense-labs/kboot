# K 标准库参考 · 异步并发、网络、密码学、TLS 1.3 与 FFI

KBoot 的异步优先服务器、纯 K PostgreSQL v3 驱动、TLS 1.3 引擎以及无锁并发 Slab，全部直接建立在 K 标准库的五大模块之上：`tasks`、`channel`/`spsc`/`mpmc`、`net`、`crypto`/`tls` 与 `ffi`。本篇总结与 KBoot 业务代码和后台任务协同使用时的核心 API。

---

## 1. `tasks` 与结构化并发（`import tasks;`）

K 语言内置 `async fn`、`await`、`using`/`dispose()` 与 `task_scope()` 结构化并发，`import tasks;` 则提供非阻塞、可嵌套的任务组合子：

```k
import tasks;

// 并行扇出两个独立异步调用并汇合结果
let user_json, orders_json = await tasks::join2(
    fetch_user_async(user_id),
    fetch_orders_async(user_id)
);

// 硬超时：落选分支在 timeout 返回前立即取消并完成排空！
let resp_bytes, ok = await tasks::timeout_bytes(fetch_upstream_async(url), 1500);
if !ok { return kboot_ddd::err_infra("upstream_timeout", "upstream exceeded 1500ms"); }

// 异构任务多路选择（例如监听连接 vs 优雅停机信号）
let evt = await tasks::select2(net::accept_async(listen_fd, -1), os::wait_cancel_async());
```

| 组合原语 | 返回类型 | 典型场景 |
| :--- | :--- | :--- |
| `tasks::join2(a, b)` / `join3(a, b, c)` | `(A, B)` / `(A, B, C)` | 并行扇出，等待全部分支完成 |
| `tasks::timeout(t, ms)` / `timeout_bytes(t, ms)` | `T, bool` / `u8[>..], bool` | 为定长值或 `u8[>..]` 异步调用施加超时 |
| `tasks::timeout_any(t, ms)` / `timeout_void(t, ms)` | `tasks::Timed<T>..` / `bool` | 变长或无返回值任务超时 |
| `tasks::race(a, b)` / `select2(a, b)` / `select3` | `T, i32` / `tasks::Select2<A, B>..` | 竞速或事件多路复用（自动取消并排空落选分支） |
| `tasks::sleep_ms_async(ms)` | `()` | 协作式异步休眠 |

---

## 2. `channel`、`spsc` 与 `mpmc` 选型

- **`import channel;`**：面向 `task_scope()` 内可取消 `async fn` 协程的异步通道（可与 `tasks::select2` / `tasks::timeout` 组合）。
- **`import spsc;`**：面向原生 OS 线程的 128 字节缓存行隔离、无等待单生产者/单消费者 `i64` 环形队列（`spsc::open`/`try_send`/`try_recv`/`close`/`release`）。
- **`import mpmc;`**：面向原生 OS 线程的多生产者/多消费者有界 `i64` FIFO 队列。

---

## 3. `net` —— 同步与可取消异步 TCP / UDP / Unix 套接字（`import net;`）

`accept`、`accept_async`、`connect_tcp` 与 `connect_tcp_async` 返回的 TCP 连接**默认启用 `TCP_NODELAY`**（避免小包写入在 Linux 触发 40 ms Delayed ACK 抖动）：

```k
import net;

let sock = await net::connect_tcp_async("127.0.0.1", 8080, 3000);
if sock <= 0 { return; }
defer net::close(sock);

let ok_w = await net::write_all_async(sock, "GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n", 3000);
var reply: u8[>..] = [];
let n = await net::read_async(sock, reply, 4096, 3000);   // >0 字节数，0=EOF，-2=超时，-1=错误
```

其他常用接口：`net::listen_tcp`、`net::set_reuseport`、`net::set_nodelay`、`net::accept_async`、`net::wait_readable_async`、`net::wait_writable_async`、`net::poll_read`、`net::local_port`、`net::peer_addr`、`net::bind_udp`、`net::recvfrom_async`、`net::sendto_async`、`net::connect_unix`。

---

## 4. `crypto` 与 `tls` —— 纯 K 密码学与 RFC 8446 TLS 1.3（`import crypto;` / `import tls;`）

在 macOS、Linux、Windows 上均零 OpenSSL 依赖：

```k
import crypto;
import tls;

// 哈希、HMAC 与 HKDF
let digest = crypto::sha256(payload);                   // u8[32]
let mac    = crypto::hmac_sha256(key, payload);         // u8[32]

// 认证加密（AEAD）
var ct: u8[>..] = [];
let ok_enc = crypto::chacha20_poly1305_seal(key32, nonce12, aad, plaintext, ct);
var pt: u8[>..] = [];
let ok_dec = crypto::chacha20_poly1305_open(key32, nonce12, aad, ct[..], pt);
// 另有 aes128_gcm_seal/open、x25519、p256_sign_der/verify_der

// 纯 K RFC 8446 TLS 1.3 握手（支持可选 mTLS 双向认证）
var ch = tls::Channel { .. };
let ok_tls = await tls::client_handshake_async(sock, "api.example.com", ca_der, ch);
if ok_tls {
    let _ = await tls::send_async(sock, ch, "GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n");
    var resp_buf: u8[>..] = [];
    let _ = await tls::receive_async(sock, ch, resp_buf);
    await tls::shutdown_async(sock, ch);
}
```

`stdlib/crypto/` 下还内置了 `crypto.argon2`、`crypto.otp`、`crypto.ed25519`、`crypto.blake3`、`crypto.sha3`、`crypto.scrypt`、`crypto.x509`、`crypto.pkcs8`、`crypto.rsa` 等扩展模块。

---

## 5. `ffi` —— 直调系统动态库与硬件原子原语（`import ffi;`）

K 通过 `extern "<lib>"` 直接绑定系统动态库，无需 C 头文件或胶水封装（`kboot-orm` 即通过此机制直调 `libsqlite3`）：

```k
import ffi;

extern "sqlite3" {
    fn sqlite3_libversion() -> u64;
}

let ver = ffi::cstr(sqlite3_libversion());              // 安全复制 C 字符串到 K u8[>..]
print("SQLite version: ", ver, "\n");
```

- **外部内存复制**：`ffi::cstr(ptr)` / `ffi::bytes(ptr, n)` 将 C 拥有的内存复制到 K 缓冲区（空指针安全返回 `false`/空值）；
- **硬件原子与 Slab 原语**：`ffi::alloc`/`free`、`atomic_load_i64`/`store_i64`/`add_i64`/`cas_i64`、`mutex_new`——构成 KBoot 全部无锁 Slab 的底层基石；
- **安全 C → K 回调桥**：`ffi::open_nonreentrant_gate` 与 `ffi::open_callback_bridge` 强制线程亲和性与有界跨线程消息传递。

---

准备好动手构建完整服务？下一步阅读：**[KBoot 实战教材（9 章） →](../tutorial.md)**
