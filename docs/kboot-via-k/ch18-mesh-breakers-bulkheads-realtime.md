# Chapter 18 · Dual-Epoch Breakers, 64B Token Buckets, Idempotency & `WsHub` FD Fencing

Service meshes and realtime hubs execute on the hottest cross-service paths. Every microsecond spent in a rate limiter or broadcast fan-out multiplies across thousands of requests per second, while subtle OS kernel mechanics—like POSIX lowest-unused file-descriptor recycling—can silently disconnect the wrong user. This chapter dissects KBoot's dual-epoch `CircuitBreaker`, 56-byte `Bulkhead`, single-cache-line 64-byte `TokenBucket`, fenced `Idempotency-Key` / KMQ streams, `WsHub` `conn_gen` fencing, and the **`80.13M ops/s`** 512-slot `WakeHub` ring buffer.

---

## 18.1 Dual-Epoch `checkfree fn` `CircuitBreaker` (`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`)

```
                    failure_count >= failure_threshold
               ┌──────────────────────────────────────────┐
               │                                          ▼
         ┌───────────┐   now >= open_until_ms     ┌─────────────┐
         │ CB_CLOSED │◄───────────────────────────│   CB_OPEN   │
         │(closed_ep)│  half_open_successes>=thr  └─────────────┘
         └───────────┘  (closed_epoch += 1)              ▲
               ▲                                         │ probe fails / timeout
               │                                         │
               │        ┌────────────────────────┐       │
               └────────│      CB_HALF_OPEN      │───────┘
                        │ (half_open_epoch += 1) │
                        │  max 1..N probes only  │
                        └────────────────────────┘
```

Look at why `kboot_mesh::CircuitBreaker` (`packages/kboot-mesh/kboot_mesh.k:219-231`) maintains **two separate 64-bit monotonic epochs**:
- **`closed_epoch`** (starts at `1`, increments on every `CB_HALF_OPEN -> CB_CLOSED` recovery): If Request #1 entered during `closed_epoch = 1`, stalled for 15 seconds while the circuit tripped and recovered to `closed_epoch = 2`, its late timeout callback carries `admitted_epoch = 1 != cb.closed_epoch` and is ignored instead of re-tripping the healthy circuit.
- **`half_open_epoch`** (starts at `0`, increments on every `CB_OPEN -> CB_HALF_OPEN` transition): Rejects late responses from a previous timed-out probe cycle.

```k
var st: i32 = 0; var ep: i64 = 0;
if !kboot_mesh::cb_allow_token(cb, kboot_ddd::now_ms(), st, ep) {
    return kboot_ddd::err_infra("circuit_open", "upstream circuit breaker is open");
}
// Every hot function (`cb_allow_token`, `cb_record_success_impl`, `cb_record_failure_impl`)
// is a compiler-proven `checkfree fn` protected by an 8-byte aligned CAS spinlock!
let ok = await call_upstream_async(req);
if ok { kboot_mesh::cb_record_success_token(cb, st, ep); }
else  { kboot_mesh::cb_record_failure_token(cb, kboot_ddd::now_ms(), st, ep); }
```

Paired with a `using` guard inside `tasks::timeout` (`AsyncFanoutTimeout.tla`), cancelled probes unconditionally decrement `half_open_in_flight` and record failure so the breaker never wedges in `CB_HALF_OPEN`.

---

## 18.2 56-Byte `Bulkhead` & 64-Byte Single-Cache-Line `TokenBucket`

- **Cancel-Safe `Bulkhead` (`kboot_mesh.k:2042`, 56 B = 1 cache line)**: `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms);` enforces `0 <= in_flight <= max_concurrent`, and `BulkheadPermit.dispose()` decrements `in_flight` atomically on timeout or cancellation (`AsyncBulkheadIsolation.tla`).
- **Single-Cache-Line `TokenBucket` (`kboot_mesh.k:2327-2440`, 64 B = 8 × `i64` words)**:
  ```k
  // tb_refill_locked (kboot_mesh.k:2363-2376): 0 floats, 0 integer divisions, 0 i64 overflow!
  let elapsed_ms = now_ms - last_ms;
  let safe_ms = if elapsed_ms > 1000000 { 1000000 } else { elapsed_ms }; // Saturate before multiply!
  let add_m = safe_ms * rate;                                            // 1 token/s == 1 milli-token/ms!
  let next_m = if cur_m + add_m > cap_m { cap_m } else { cur_m + add_m };
  ```
  Acquiring the spinlock at `[+0]` pulls all 8 words (`lock, cap_milli, rate, tokens_milli, last_refill_ms, consumed, rejected, closed`) into L1d in **one 64-byte cache-line fill** (`TokenBucketLimiter.tla`: `TokensWithinBounds`, `ConservationLaw`).
- **AWS Full-Jitter `RetryPolicy` (`kboot_mesh.k:2442-2460`)**: `kboot_mesh::retry_delay_jitter_ms(policy, attempt_idx, seed)` computes `uniform(0, min(max_delay_ms, base_delay_ms * 2^attempt_idx))` with overflow-safe doubling (`if ceil >= cap / 2 { ceil = cap; break; }`), dispersing synchronized thundering-herd retries.

---

## 18.3 Fenced `Idempotency-Key` & Atomic KMQ Stream Offsets

- **`IdempotencyInbox.tla`**: `kboot_mesh::idempotency_begin_fenced` (`kboot_mesh.k:559`) acquires an epoch-fenced lease for `(scope_key, request_hash)`: identical retry replays cached HTTP status/body, mismatched payload hash fails immediately with `409 Conflict`, and `kboot_mesh::idempotency_complete_fenced` (`kboot_mesh.k:578`) rejects writes from expired leases.
- **`StreamConsumerOffset.tla`**: `kboot_mesh::kmq_http_produce_async` (`kboot_mesh.k:1623`) / `kmq_http_poll_async` (`kboot_mesh.k:1649`) pair with `kboot_mesh::stream_consume_atomic` (`kboot_mesh.k:876`), updating domain state and `_kboot_stream_offsets` in **one SQL transaction**.

---

## 18.4 POSIX Kernel `fdtable` Recycling Physics, `WsHub` `conn_gen` & `80.13M ops/s` `WakeHub`

POSIX mandates that `accept()` allocate the **lowest unused non-negative integer** from the process kernel `fdtable` bitmap:

```
Kernel open_fds bitmap:  [... 15:1 | 16:1 | 17:1 (Client A) | 18:1 ...]
  t = 0.0 ms   Client A disconnects -> close(17) flips bit 17 -> 0
  t = 2.0 ms   Client B connects    -> accept() scans bitmap, hands fd = 17 to Client B!
  t = 2.5 ms   Delayed broadcast/revoke task calls raw close(17) -> KILLS INNOCENT CLIENT B!
```

`kboot_realtime::WsHub` (`packages/kboot-realtime/kboot_realtime.k:1045-1297`) stamps every subscription with a 64-bit monotonic `conn_gen` (`kboot_realtime::ws_hub_subscribe_gen`). Both `kboot_realtime::ws_hub_close_client_fenced(hub, sock, conn_gen)` (`kboot_realtime.k:1091`) and `kboot_realtime::ws_hub_revoke_tenant_actor` (`kboot_realtime.k:1267`) verify `(sock, conn_gen)` atomically under `rt_lock_acquire()`, eliminating cross-client FD-reuse kills (`WsHubLifecycle.tla`: `NoCrossClientFdClose`, `NoBroadcastToClosedSocket`).

For high-frequency SSE fan-out, `WakeHub` uses a zero-allocation **512-slot power-of-2 ring buffer** (`idx = seq & 511`, contiguous cache lines, 0 heap allocation per publish)—achieving **`80.13M ops/s`** (`1.34x` faster than Rust's pre-allocated 512-slot ring at `59.62M ops/s`).

---

Next: **[Chapter 19 · Fail-Closed TLA+ / TLC 2.19 Methodology & 5 Real Counterexample Forensics →](ch19-tla-methodology-and-counterexamples.md)**
