# Chapter 3 · Atomics, x86-64 TSO vs ARM64 Weak Ordering & Lock-Free Slabs

Concurrent code that "works on my x86 laptop" routinely corrupts state on ARM64 servers (AWS Graviton, Apple Silicon). Why? Because **x86-64 implements Total Store Order (TSO)** while **ARM64 implements a Weak Memory Model** where hardware store buffers and out-of-order load/store queues freely reorder independent memory operations unless constrained by hardware memory barriers. This chapter connects CPU memory models directly to KBoot's 5 atomic slab handles (`TokenBucket`, `Bulkhead`, `WorkerPoolControl`, `DiSession`, `PgAsyncPool`).

---

## 3.1 x86-64 TSO vs ARM64 Weak Ordering in Hardware

| Memory Reordering Hazard | x86-64 (TSO) Hardware Behavior | ARM64 (Weak) Hardware Behavior | How `ffi::atomic_*` Protects KBoot |
| :--- | :--- | :--- | :--- |
| Load-Load / Store-Store | Preserved by hardware | **Can reorder** across out-of-order LSU | Emits Acquire (`LDAR`) / Release (`STLR`) or `DMB ISH` |
| Store-Load (Store Buffer) | **Can reorder** (local store sits in store buffer while later load bypasses) | **Can reorder** | `atomic_cas_i64` emits `LOCK CMPXCHG` (x86) / `CASAL` or `LDAXR`+`STLXR` (ARM64) |
| Atomic Read-Modify-Write | `LOCK XADD` / `LOCK CMPXCHG` drains store buffer | ARMv8.1+ LSE single-op `LDADDAL` / `CASAL` (`--cpu=native`) | Zero software retry loops on Graviton3 / Apple Silicon |

When `kboot` compiles with `-O3 --lto --cpu=native` on ARM64, LLVM lowers `ffi::atomic_cas_i64` and `ffi::atomic_add_i64` into ARMv8.1 **Large System Extensions (LSE)** single-instruction atomics (`CASAL`, `LDADDAL`) instead of legacy `LDAXR`/`STLXR` load-linked/store-conditional loops—cutting contended atomic latency by 2–4x on multi-core servers.

---

## 3.2 Spin-64-Then-Yield vs OS Kernel Futexes (`tb_lock`)

Acquiring a POSIX `pthread_mutex_t` that blocks in the kernel requires a `futex()` / `ulock_wait()` syscall (~300–800 ns) plus thread descheduling (~1–3 µs). Yet for a 10-nanosecond critical section—like updating `tokens_milli` inside `TokenBucket`—blocking immediately wastes 100x more CPU than waiting a few cycles. Conversely, spinning forever starves sibling threads on oversubscribed VMs.

KBoot uses a **two-phase hybrid spinlock** (`packages/kboot-mesh/kboot_mesh.k:2334-2344`):

```k
fn tb_lock(tb: TokenBucket) {
    var spins: i64 = 0;
    while !ffi::atomic_cas_i64(tb.ptr, 0, 1) {
        spins += 1;
        if spins > 64 { sleep_ms(0); spins = 0; }   // Yield CPU timeslice after 64 spins
    }
}

fn tb_unlock(tb: TokenBucket) {
    ffi::atomic_store_i64(tb.ptr, 0);               // Release-ordered store makes payload visible
}
```

- **Uncontended fast path**: 1 `CASAL` (~4–6 ns), 0 syscalls, 0 kernel transitions.
- **Short contention**: Resolves in < 64 spin iterations while the lock holder executes ~20 instructions on a sibling core.
- **Oversubscription / preemption**: If the lock holder was preempted by the OS scheduler, spinning > 64 times yields via `sleep_ms(0)` so the OS immediately schedules the lock holder to finish and release.

---

## 3.3 Solving the Hardware ABA Problem with Monotonic Generations

In lock-free and slab-indexed pools, pointer/slot reuse creates the **ABA hazard**:
1. Thread 1 reads `slot[3]` carrying `sock = 17` (state A).
2. Thread 1 is preempted; Thread 2 closes `sock = 17`, reuses `slot[3]` for a brand-new connection (state B), and eventually closes that too, leaving `slot[3]` looking identical (state A').
3. Thread 1 resumes and releases or closes `slot[3]`—corrupting the new tenant's connection!

KBoot eliminates ABA structurally across every shared pool and hub by pairing every slot index with a **64-bit monotonic generation counter** (`slot_gen` in `PgAsyncPool`, `lease_epoch` in `JobQueueLease` / `DistributedLock`, `conn_gen` in `WsHub`, `cache_epoch` in `LayeredCache`). Because a 64-bit integer incrementing at 10 million ops/sec takes **58,494 years** to wrap around, an expired generation can never collide with a future owner.

---

## 3.4 Exact Byte & Cache-Line Map of KBoot's 5 Core Atomic Slabs

Every concurrent handle passed by value across `task_scope()` fibers wraps a single 8-byte `ptr: u64` pointing to an aligned `i64` slab, paired with a `fn dispose(h: Handle&)` destructor:

| Handle Struct | Total Size | Cache Lines (64B) | Exact 8-Byte Word Map (`ptr + byte_offset`) | Verified By |
| :--- | :---: | :---: | :--- | :--- |
| **`WorkerPoolControl`** (`kboot_queue.k:1136`) | **48 B** | **1 line** | `[+0]=stopping, [+8]=in_flight, [+16]=claimed, [+24]=completed, [+32]=failed, [+40]=max_concurrency` | `AsyncWorkerPoolDrain.tla` |
| **`Bulkhead`** (`kboot_mesh.k:2042`) | **56 B** | **1 line** | `[+0]=lock, [+8]=max_conc, [+16]=in_flight, [+24]=waiters, [+32]=rejected, [+40]=closed, [+48]=gen` | `AsyncBulkheadIsolation.tla` |
| **`TokenBucket`** (`kboot_mesh.k:2330`) | **64 B** | **1 line** | `[+0]=lock, [+8]=cap_milli, [+16]=refill_per_sec, [+24]=tokens_milli, [+32]=last_refill_ms, [+40]=consumed, [+48]=rejected, [+56]=closed` | `TokenBucketLimiter.tla` |
| **`DiSession`** (`kboot_config.k:1697`) | **192 B** | **3 lines** | `[+0]=status, [+8]=depth, [+16]=max_depth, [+24]=resolved, [+32]=overrides, [+40]=closed, [+48..175]=active_stack[16]` | `DiGraphResolution.tla` |
| **`PgAsyncPool`** (`kboot_orm.k:6402`) | **1,088 B** | **17 lines** | Header `[+0..56]` (`lock, closed, max_conns, active, idle, checkouts, stale_rej, timeouts`) + 32 slots × 32B (`state, sock, lease_gen, reserved`) | `PgAsyncPool.tla` |

Notice the hardware discipline: `WorkerPoolControl` (48 B), `Bulkhead` (56 B), and `TokenBucket` (64 B) each fit inside **a single 64-byte CPU cache line**. Locking `[+0]` pulls all payload words into L1d in the **same single cache-line fill**, so every subsequent field read/write inside the critical section hits L1d in 4 cycles with zero secondary cache misses.

---

Next: **[Chapter 4 · Compile-Time Metaprogramming, Zero-Proxy AOP & `@Injectable` DI →](ch04-comptime-metaprogramming-aop-di.md)**
