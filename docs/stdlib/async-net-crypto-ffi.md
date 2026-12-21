# K Standard Library · Async Concurrency, Net, Crypto, TLS 1.3 & FFI

KBoot's async-first server, PostgreSQL v3 driver, TLS 1.3 engine, and lock-free slabs are all built directly on five K standard library modules: `tasks`, `channel`/`spsc`/`mpmc`, `net`, `crypto`/`tls`, and `ffi`. This reference covers the exact APIs you will combine with KBoot handlers and background workers.

---

## 1. `tasks` & Structured Concurrency (`import tasks;`)

K provides language-level `async fn`, `await`, `using`/`dispose()`, and `task_scope()` structured concurrency, complemented by non-blocking combinators in `import tasks;`:

```k
import tasks;

// Run two independent async calls concurrently (fan-out / fan-in)
let user_json, orders_json = await tasks::join2(
    fetch_user_async(user_id),
    fetch_orders_async(user_id)
);

// Bounded timeout: losing branch is cancelled and drained BEFORE timeout returns!
let resp_bytes, ok = await tasks::timeout_bytes(fetch_upstream_async(url), 1500);
if !ok { return kboot_ddd::err_infra("upstream_timeout", "upstream exceeded 1500ms"); }

// Race / select across heterogeneous tasks (e.g. accept vs graceful SIGTERM)
let evt = await tasks::select2(net::accept_async(listen_fd, -1), os::wait_cancel_async());
```

| Combinator | Return Type | When to Use |
| :--- | :--- | :--- |
| `tasks::join2(a, b)` / `join3(a, b, c)` | `(A, B)` / `(A, B, C)` | Parallel fan-out waiting for all branches |
| `tasks::timeout(t, ms)` / `timeout_bytes(t, ms)` | `T, bool` / `u8[>..], bool` | Hard deadline on fixed-size or `u8[>..]` tasks |
| `tasks::timeout_any(t, ms)` / `timeout_void(t, ms)` | `tasks::Timed<T>..` / `bool` | Deadlines on dynamic/void tasks |
| `tasks::race(a, b)` / `select2(a, b)` / `select3` | `T, i32` / `tasks::Select2<A, B>..` | First-to-finish (cancels and drains losers automatically) |
| `tasks::sleep_ms_async(ms)` | `()` | Cooperative async delay |

---

## 2. `channel`, `spsc` & `mpmc` — Choosing the Right Queue

- **`import channel;`**: Cancellable async channels for `async fn` tasks inside `task_scope()` (works seamlessly with `tasks::select2` / `tasks::timeout`).
- **`import spsc;`**: Wait-free 128-byte cache-line-padded Single-Producer / Single-Consumer `i64` ring buffer for native OS threads (`spsc::open`, `try_send`, `try_recv`, `close`, `release`).
- **`import mpmc;`**: Multi-Producer / Multi-Consumer bounded `i64` FIFO queue for native OS threads (`mpmc::open`, `try_send`, `try_recv`, `close`, `release`).

---

## 3. `net` — Sync & Cancellable Async TCP / UDP / Unix Sockets (`import net;`)

TCP sockets returned by `accept`, `accept_async`, `connect_tcp`, and `connect_tcp_async` enable **`TCP_NODELAY` by default** (avoiding Linux 40 ms Delayed ACK stalls on small writes):

```k
import net;

// Non-blocking cancellable async TCP client
let sock = await net::connect_tcp_async("127.0.0.1", 8080, 3000);
if sock <= 0 { return; }
defer net::close(sock);

let ok_w = await net::write_all_async(sock, "GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n", 3000);
var reply: u8[>..] = [];
let n = await net::read_async(sock, reply, 4096, 3000);   // >0 bytes, 0=EOF, -2=timeout, -1=err
```

Core socket helpers: `net::listen_tcp`, `net::set_reuseport`, `net::set_nodelay`, `net::accept_async`, `net::wait_readable_async`, `net::wait_writable_async`, `net::poll_read`, `net::local_port`, `net::peer_addr`, `net::bind_udp`, `net::recvfrom_async`, `net::sendto_async`, `net::connect_unix`.

---

## 4. `crypto` & `tls` — Pure-K Cryptography & RFC 8446 TLS 1.3 (`import crypto;` / `import tls;`)

Zero OpenSSL dependency across macOS, Linux, and Windows:

```k
import crypto;
import tls;

// Hashing, HMAC & HKDF
let digest = crypto::sha256(payload);                   // u8[32]
let mac    = crypto::hmac_sha256(key, payload);         // u8[32]

// Authenticated Encryption (AEAD)
var ct: u8[>..] = [];
let ok_enc = crypto::chacha20_poly1305_seal(key32, nonce12, aad, plaintext, ct);
var pt: u8[>..] = [];
let ok_dec = crypto::chacha20_poly1305_open(key32, nonce12, aad, ct[..], pt);
// Also crypto::aes128_gcm_seal / aes128_gcm_open, crypto::x25519, crypto::p256_sign_der / p256_verify_der

// Pure-K RFC 8446 TLS 1.3 client/server handshake (supports optional mTLS)
var ch = tls::Channel { .. };
let ok_tls = await tls::client_handshake_async(sock, "api.example.com", ca_der, ch);
if ok_tls {
    let _ = await tls::send_async(sock, ch, "GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n");
    var resp_buf: u8[>..] = [];
    let _ = await tls::receive_async(sock, ch, resp_buf);
    await tls::shutdown_async(sock, ch);
}
```

Additional pure-K crypto sub-modules shipped in `stdlib/crypto/`: `crypto.argon2`, `crypto.otp`, `crypto.ed25519`, `crypto.blake3`, `crypto.sha3`, `crypto.scrypt`, `crypto.x509`, `crypto.pkcs8`, `crypto.rsa`.

---

## 5. `ffi` — Direct C Shared Libraries & Atomics (`import ffi;`)

K calls dynamic shared libraries directly via `extern "<lib>"` without C headers or wrapper code (which is how `kboot-orm` calls `libsqlite3`):

```k
import ffi;

extern "sqlite3" {
    fn sqlite3_libversion() -> u64;
}

let ver = ffi::cstr(sqlite3_libversion());              // Copies C string safely into K u8[>..]
print("SQLite version: ", ver, "\n");
```

- **Memory copying**: `ffi::cstr(ptr)` / `ffi::bytes(ptr, n)` copy external C memory into K-owned buffers (returning `false`/empty on null pointers).
- **Hardware atomics & slabs**: `ffi::alloc`, `ffi::free`, `ffi::atomic_load_i64`, `ffi::atomic_store_i64`, `ffi::atomic_add_i64`, `ffi::atomic_cas_i64`, `ffi::mutex_new` — used to build KBoot's lock-free slabs (`Bulkhead`, `TokenBucket`, `PgAsyncPool`, `DiSession`).
- **Safe C -> K callbacks**: `ffi::open_nonreentrant_gate` and `ffi::open_callback_bridge` enforce thread affinity and bounded cross-thread message delivery without touching K's thread-local data stack.

---

Ready to build real apps? Continue to **[Complete KBoot Textbook (9 Chapters) →](../tutorial.md)**
