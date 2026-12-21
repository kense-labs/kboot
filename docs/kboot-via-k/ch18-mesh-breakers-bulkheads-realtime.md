# Chapter 18 · Dual-Epoch Breakers, 64B Token Buckets, Idempotency & `WsHub` FD Fencing

Service meshes and realtime hubs sit on the hottest cross-service paths. Every microsecond spent in a rate limiter or event fan-out multiplies across thousands of requests per second, while every subtle OS quirk—such as POSIX file-descriptor integer recycling—can silently disconnect the wrong user. This chapter covers KBoot's dual-epoch `CircuitBreaker`, 56-byte `Bulkhead`, 64-byte single-cache-line `TokenBucket`, fenced `Idempotency-Key` / KMQ streams, `WsHub` `conn_gen` fencing, and the **`80.13M ops/s`** 512-slot `WakeHub` ring buffer.

---

## 18.1 Dual-Epoch `checkfree fn` `CircuitBreaker` (`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`)

`kboot_mesh::CircuitBreaker` (`packages/kboot-mesh/kboot_mesh.k:219-231`) maintains **two independent monotonic epochs**:
- `closed_epoch` (starts at `1`, increments on every `HalfOpen -> Closed` recovery): rejects stale timeouts from an older `Closed` epoch so they cannot immediately re-trip a freshly recovered circuit.
- `half_open_epoch` (starts at `0`, increments on every `Open -> HalfOpen` probe window): rejects late callbacks from an earlier timed-out probe.

```k
// packages/kboot-mesh/kboot_mesh.k:219-231
struct CircuitBreaker {
    state: i32 = 0,               // 0=CB_CLOSED, 1=CB_OPEN, 2=CB_HALF_OPEN
    failure_count: i64 = 0,       failure_threshold: i64 = 5,
    open_until_ms: i64 = 0,       reset_timeout_ms: i64 = 10000,
    half_open_in_flight: i64 = 0, half_open_max_probes: i64 = 1,
    half_open_successes: i64 = 0, success_threshold: i64 = 2,
    half_open_epoch: i64 = 0,     closed_epoch: i64 = 1,
}
```

All three hot functions (`cb_allow_token`, `cb_record_success_impl`, `cb_record_failure_impl`) are compiler-proven **`checkfree fn`**, compute `open_until_ms` via saturating `kboot_orm::orm_sat_exp_ms` (zero `i64` overflow), and synchronize via an 8-byte aligned CAS spinlock (Ch 2 §2.5). Paired with a `using` guard inside `tasks::timeout` (`AsyncFanoutTimeout.tla`), cancelled probes unconditionally release `half_open_in_flight` and record failure.

---

## 18.2 56-Byte `Bulkhead` & 64-Byte Single-Cache-Line `TokenBucket`

- **Cancel-Safe `Bulkhead` (`kboot_mesh.k:2042`, 56 B = 1 cache line)**: `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms);` enforces `0 <= in_flight <= max_concurrent`, and `BulkheadPermit.dispose()` decrements `in_flight` on timeout or cancellation (`AsyncBulkheadIsolation.tla`).
- **Single-Cache-Line `TokenBucket` (`kboot_mesh.k:2327-2440`, 64 B = 8 × `i64`)**:
  - Stores capacity and balance in integer **milli-tokens** (`capacity * 1000`).
  - Because `1 token/sec == 1 milli-token/ms`, `tb_refill_locked` adds `safe_ms * rate` using **zero floating-point math and zero integer division**, saturating `elapsed_ms` at `1,000,000` ms to eliminate `i64` overflow after long idle gaps (`TokenBucketLimiter.tla`: `TokensWithinBounds`, `ConservationLaw`).
  - Locking `[+0]` pulls all 8 words into L1d in a single cache-line fill (~4 cycles for every subsequent word!).
- **Full-Jitter `RetryPolicy` (`kboot_mesh.k:2442-2460`)**: `kboot_mesh::retry_delay_jitter_ms(policy, attempt_idx, seed)` samples uniformly in `[0, min(max_delay_ms, base_delay_ms * 2^attempt_idx)]` with overflow-safe doubling (`if ceil >= cap / 2 { ceil = cap; break; }`), dispersing thundering-herd retry spikes.

---

## 18.3 Fenced `Idempotency-Key` & Atomic KMQ Stream Offsets

- **`IdempotencyInbox.tla`**: `kboot_mesh::idempotency_begin_fenced` (`kboot_mesh.k:559`) acquires an epoch-fenced lease for `(scope_key, request_hash)`: duplicate same-hash replays cached status/body, duplicate different-hash rejects with `409 Conflict`, and `kboot_mesh::idempotency_complete_fenced` (`kboot_mesh.k:578`) prevents timed-out workers from overwriting newer attempts.
- **`StreamConsumerOffset.tla`**: `kboot_mesh::kmq_http_produce_async` (`kboot_mesh.k:1623`) and `kboot_mesh::kmq_http_poll_async` (`kboot_mesh.k:1649`) pair with `kboot_mesh::stream_consume_atomic` (`kboot_mesh.k:876`), updating domain tables and `_kboot_stream_offsets` in **one SQL transaction**.

---

## 18.4 POSIX Kernel FD Recycling Physics, `WsHub` `conn_gen` & `80.13M ops/s` `WakeHub`

UNIX kernels (Linux `alloc_fd`, macOS `fdalloc`) are required by POSIX to allocate the **lowest unused non-negative file descriptor integer** on every `accept()`:
1. Client A connects and receives `fd = 17`.
2. Client A disconnects; `close(17)` returns `17` to the free bitmap.
3. 2 milliseconds later, Client B connects and the kernel hands out **`fd = 17`** again.
4. A delayed tenant-revocation or broadcast-error handler holding stale `sock = 17` calls `close(17)`—**killing innocent Client B's TCP socket**!

`kboot_realtime::WsHub` (`packages/kboot-realtime/kboot_realtime.k:1045-1297`) stamps every subscription with a 64-bit monotonic `conn_gen` via `kboot_realtime::ws_hub_subscribe_gen`. Both `kboot_realtime::ws_hub_close_client_fenced(hub, sock, conn_gen)` (`kboot_realtime.k:1091`) and `kboot_realtime::ws_hub_revoke_tenant_actor` (`kboot_realtime.k:1267`) verify `(sock, conn_gen)` atomically under `rt_lock_acquire()`, making cross-client FD-reuse kills impossible (`WsHubLifecycle.tla`: `NoCrossClientFdClose`, `NoBroadcastToClosedSocket`).

For ultra-low-latency SSE fan-out, `WakeHub` uses a zero-allocation **512-slot power-of-2 ring buffer** (`idx = seq & 511`, contiguous cache lines, zero heap allocation per event)—sustaining **`80.13M ops/s`** (`1.34x` faster than Rust's pre-allocated 512-slot ring at `59.62M ops/s`).

---

Next: **[Chapter 19 · Fail-Closed TLA+ / TLC 2.19 Methodology & 5 Real Counterexample Forensics →](ch19-tla-methodology-and-counterexamples.md)**
