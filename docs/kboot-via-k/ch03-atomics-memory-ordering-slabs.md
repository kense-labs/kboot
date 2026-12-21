# Chapter 3 · Atomics, x86-64 TSO vs ARM64 Weak Ordering & Lock-Free Slabs

Concurrent code that passes every test on an x86-64 laptop routinely corrupts data on ARM64 servers (AWS Graviton, Apple Silicon). The root cause is not software randomness—it is the hardware difference between **x86-64 Total Store Order (TSO)** and **ARM64's Weak Memory Model**. This chapter walks through the classic Store-Buffer litmus test, compares ARM64 LL/SC vs ARMv8.1 LSE atomic assembly, analyzes KBoot's two-phase spinlock under multi-core contention, and maps every byte of KBoot's 5 core atomic slabs.

---

## 3.1 The Store-Buffer Litmus Test: Why Hardware Reorders Your Code

Consider two shared variables `x = 0, y = 0` running simultaneously on Core 0 and Core 1 with plain (non-atomic) loads and stores:

```
Core 0                          Core 1
  x = 1;  // Sits in Core 0's     y = 1;  // Sits in Core 1's
          // private Store Buffer          // private Store Buffer
  r1 = y; // Reads L1d (sees 0!)  r2 = x; // Reads L1d (sees 0!)

Hardware outcome: r1 == 0 AND r2 == 0  (POSSIBLE ON BOTH x86-64 AND ARM64!)
```

Even on x86-64 TSO, each core buffers writes in a private **Store Buffer** to avoid stalling on MESI RFO ownership before proceeding to the next instruction; a subsequent load to a *different* address (`y`) bypasses the store buffer and reads stale L1d! On **ARM64 (Weak Memory Model)**, the hardware goes even further—freely reordering Load-Load, Load-Store, and Store-Store across out-of-order Load/Store Units unless explicit hardware barriers constrain it:

| Reordering Pair | x86-64 (TSO) | ARM64 (Weak) | Hardware Instruction Emitted by `ffi::atomic_*` |
| :--- | :---: | :---: | :--- |
| Load -> Load / Store -> Store | Preserved | **Can Reorder** | ARM64 `LDAR` (Acquire) / `STLR` (Release) / `DMB ISH` |
| Store -> Load (Store Buffer) | **Can Reorder** | **Can Reorder** | x86 `LOCK CMPXCHG` / `MFENCE`; ARM64 `CASAL` / `DMB ISH` |
| Atomic Read-Modify-Write | `LOCK XADD` / `LOCK CMPXCHG` | Legacy `LDAXR`+`STLXR` loop OR ARMv8.1 LSE `CASAL`/`LDADDAL` | Single-instruction LSE under `-O3 --lto --cpu=native` |

---

## 3.2 ARM64 LL/SC Loops vs ARMv8.1 LSE Single-Instruction Atomics

Compare what an `atomic_add_i64` compiles to on ARM64 with and without `--cpu=native` (LSE):

```asm
; Legacy ARMv8.0 LL/SC (suffers livelock retries under high multi-core contention):
.Lretry:
  ldaxr x8, [x0]           ; Load-Acquire Exclusive (marks cache-line reservation monitor)
  add   x9, x8, x1
  stlxr w10, x9, [x0]      ; Store-Release Exclusive (FAILS if any other core touched cache line!)
  cbnz  w10, .Lretry       ; Retry loop burns interconnect bandwidth on 16+ core servers

; ARMv8.1+ LSE (`k build -O3 --lto --cpu=native` on Apple Silicon / Graviton 3/4):
  ldaddal x1, x8, [x0]     ; Single hardware-atomic Acquire-Release Fetch-Add executed near cache!
```

LSE moves the read-modify-write directly into the cache controller / interconnect mesh—eliminating exclusive-monitor livelock and cutting contended atomic latency by **2–4x** on multi-core ARM64 hosts.

---

## 3.3 Acquire/Release Synchronization & Spin-64-Then-Yield (`tb_lock`)

Blocking on an OS `pthread_mutex_t` triggers a `futex()`/`ulock_wait()` syscall (~300–800 ns) plus thread descheduling (~1–3 µs)—100x slower than a 10-nanosecond critical section like updating `TokenBucket.tokens_milli`. Conversely, spinning indefinitely starves the preempted lock holder on oversubscribed containers.

`packages/kboot-mesh/kboot_mesh.k:2334-2344` implements a **two-phase hybrid spinlock** paired with Acquire/Release ordering:

```k
fn tb_lock(tb: TokenBucket) {
    var spins: i64 = 0;
    while !ffi::atomic_cas_i64(tb.ptr, 0, 1) {     // Acquire barrier: sees all prior writes by previous holder!
        spins += 1;
        if spins > 64 { sleep_ms(0); spins = 0; }   // Yield CPU timeslice after 64 failed CAS attempts
    }
}

fn tb_unlock(tb: TokenBucket) {
    ffi::atomic_store_i64(tb.ptr, 0);               // Release barrier: flushes all payload writes before lock=0!
}
```

- **Happens-Before Edge**: Every store inside the critical section (`tokens_milli`, `last_refill_ms`, `total_consumed`) happens strictly before `atomic_store_i64(tb.ptr, 0)` (Release), which synchronizes-with the next core's successful `atomic_cas_i64(tb.ptr, 0, 1)` (Acquire)—guaranteeing zero stale reads on ARM64.
- **Uncontended cost**: ~4–6 ns (1 `CASAL` + 1 `STLR`), 0 kernel traps.
- **Preemption safety**: After 64 spins (~400 ns), `sleep_ms(0)` yields the core so the OS scheduler immediately resumes a preempted lock holder.

---

## 3.4 Solving the Hardware ABA Problem with 64-Bit Monotonic Epochs

Slot-indexed pools suffer from **ABA**: Core 0 reads `slot[3]` (`sock = 17`, state A) and stalls; Core 1 closes `sock = 17`, assigns `slot[3]` to a new client (state B), and recycles it; Core 0 wakes up and releases `slot[3]`—corrupting the new tenant! KBoot pairs every reusable slot with a **64-bit monotonic generation** (`lease_gen` in `PgAsyncPool`, `lease_epoch` in `JobQueueLease`/`DistributedLock`, `conn_gen` in `WsHub`, `cache_epoch` in `LayeredCache`). At 10M ops/sec, a 64-bit counter takes **58,494 years** to wrap—eliminating ABA permanently.

---

## 3.5 Exact Byte & 64-Byte Cache-Line Map of KBoot's 5 Core Atomic Slabs

| Handle Struct | Total Size | 64B Cache Lines | Exact 8-Byte Word Map (`ptr + byte_offset`) | Verified By |
| :--- | :---: | :---: | :--- | :--- |
| **`WorkerPoolControl`** (`kboot_queue.k:1136`) | **48 B** | **1 line** | `[+0]=stopping, [+8]=in_flight, [+16]=claimed, [+24]=completed, [+32]=failed, [+40]=max_concurrency` | `AsyncWorkerPoolDrain.tla` |
| **`Bulkhead`** (`kboot_mesh.k:2042`) | **56 B** | **1 line** | `[+0]=lock, [+8]=max_conc, [+16]=in_flight, [+24]=waiters, [+32]=rejected, [+40]=closed, [+48]=gen` | `AsyncBulkheadIsolation.tla` |
| **`TokenBucket`** (`kboot_mesh.k:2330`) | **64 B** | **1 line** | `[+0]=lock, [+8]=cap_milli, [+16]=refill_per_sec, [+24]=tokens_milli, [+32]=last_refill_ms, [+40]=consumed, [+48]=rejected, [+56]=closed` | `TokenBucketLimiter.tla` |
| **`DiSession`** (`kboot_config.k:1697`) | **192 B** | **3 lines** | `[+0]=status, [+8]=depth, [+16]=max_depth, [+24]=resolved, [+32]=overrides, [+40]=closed, [+48..175]=active_stack[16]` | `DiGraphResolution.tla` |
| **`PgAsyncPool`** (`kboot_orm.k:6402`) | **1,088 B** | **17 lines** | Header `[+0..56]` (`lock, closed, max_conns, active, idle, checkouts, stale_rej, timeouts`) + 32 slots × 32B (`state, sock, lease_gen, reserved`) | `PgAsyncPool.tla` |

Because `WorkerPoolControl` (48 B), `Bulkhead` (56 B), and `TokenBucket` (64 B) each fit inside **a single 64-byte cache line**, acquiring `[+0]` pulls all payload words into L1d in one fill—every field read/write inside the critical section hits L1d in 4 cycles with zero secondary misses.

---

Next: **[Chapter 4 · Compile-Time Metaprogramming, Zero-Proxy AOP & `@Injectable` DI →](ch04-comptime-metaprogramming-aop-di.md)**
