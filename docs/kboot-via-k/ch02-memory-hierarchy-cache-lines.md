# Chapter 2 · Memory Hierarchy, 64-Byte Cache Lines & False Sharing

CPU clock speeds stopped scaling twenty years ago; memory bandwidth and cache-line traffic now govern backend throughput. A single L3 miss to DRAM (~80–100 ns) stalls a 3.5 GHz core for **300+ clock cycles**—enough time to execute ~1,500 ALU instructions. This chapter dissects how KBoot structures its data in memory to keep hot bytes inside L1d/L2 cache lines, eliminate pointer chasing, prevent cross-core MESI false sharing, and avoid split-lock penalties.

<!-- KB_LAB:cache_line -->

---

## 2.1 Spatial Locality, Hardware Prefetchers & `u8[..N]` AoS Layout

When a CPU core reads a single byte at address `0x1004`, the memory controller does not fetch 1 byte from DRAM—it fetches an entire **64-byte cache line** (`0x1000..0x103F`; 128 bytes on Apple Silicon M-series L2 coherence granules). Additionally, hardware **L1/L2 stride prefetchers** detect sequential linear addresses (`+224 B`, `+224 B`, ...) and pull the next cache lines before your loop even reaches them.

Compare iterating 1,000 orders in a GC/boxed runtime vs KBoot's fixed-capacity `u8[..N]` struct array:

```
Boxed / Heap-String Runtime (Pointer Chasing — Defeats Hardware Prefetcher):
  Array[i] ──▶ Order* (DRAM miss #1) ──▶ id: String* (DRAM miss #2)
                                     └──▶ email: String* (DRAM miss #3)

KBoot Fixed-Cap Value Struct (Contiguous Stack / Vec — 100% Sequential Stride):
  struct Order (~224 B = 3.5 cache lines, zero pointers!)
  ┌──────────┬───────────────┬──────────────┬─────────┬───────────────┐
  │ id[..63] │ email[..127]  │ amount_cents │ version │ updated_at_ms │
  └──────────┴───────────────┴──────────────┴─────────┴───────────────┘
```

- **Zero allocator metadata**: No 16-byte JVM object header, no 8-byte `malloc` chunk header per string, no GC card-table dirtying on field writes.
- **UTF-8 safe truncation**: `kboot_ddd::clip(s, 63)` and `kboot_config::clip_utf8(s, 127)` scan backward over UTF-8 continuation bytes (`(s[end] & 0xC0) == 0x80`) so bounded buffers never split multi-byte characters.

---

## 2.2 Arena Packing (`root struct Config`) vs Per-Key Heap Fragmentation

When values genuinely have unbounded length—such as arbitrary `.env` entries in `kboot_config::Config`—allocating one heap string per key scatters pointers across dozens of 4 KiB virtual pages. KBoot uses K's `root struct` arena layout:

```
Config (root struct)
├── entries: ConfigEntry[>..<]   -> [{ key: u8[..127], val_off: i64, val_len: i64 }, ...]
├── arena:   u8[>..]             -> 1 contiguous UTF-8 byte buffer ("KSpace8080true...")
└── index:   i64[>..<]           -> open-addressed power-of-2 hash table (-1 = empty)
```

All configuration values live in a **single virtual page cluster**. Lookups hit the power-of-2 open-addressed `index` with linear probing (L1 cache friendly) and slice `arena[val_off..val_off + val_len]` without copying. Repeated hot-reload overwrites reclaim dead arena bytes via `config_compact_arena`.

---

## 2.3 Stack Fast-Path + Heap Overflow (`Request` & `Response`)

In `packages/kboot-http/kboot_http.k:5238-5288`, `Request` (~4.5 KB) and `Response` (~3.7 KB) use a hybrid **inline stack buffer + explicit overflow slab** design:

```k
struct Request {
    method: u8[16] = [0; 16],       method_len: i32 = 0,
    path: u8[256] = [0; 256],       path_len: i32 = 0,
    query: u8[256] = [0; 256],      query_len: i32 = 0,
    remote_ip: u8[64] = [0; 64],    auth: u8[256] = [0; 256],
    org_id: u8[64] = [0; 64],       project_id: u8[64] = [0; 64],
    traceparent: u8[64] = [0; 64],  mtls_cn: u8[64] = [0; 64],
    param0: u8[128] = [0; 128],     param_buf: u8[256] = [0; 256],
    param_k0: i32[8] = [0; 8],      param_k1: i32[8] = [0; 8],
    param_v0: i32[8] = [0; 8],      param_v1: i32[8] = [0; 8],
    raw_hdrs: u8[1024] = [0; 1024], raw_hdrs_len: i32 = 0,
    body: u8[2048] = [0; 2048],     body_len: i32 = 0,       // Inline fast path (0 malloc!)
    body_ext_ptr: u64 = 0,          body_ext_len: i64 = 0,   // Overflow (> 2 KiB), freed by dispose()
    ...
}
```

Why 2 KiB inline (`Request.body[2048]`) and 3 KiB inline (`Response.body[3072]`)?
1. **L1d hot stack top**: The top 8–16 KiB of every active worker stack stays permanently hot in L1d (~1 ns latency). Over 99% of REST JSON API payloads are under 2 KiB, so parsing, validating, and responding execute **zero `malloc`/`free` syscalls or allocator lock acquisitions**.
2. **Stack guard-page safety**: Keeping `Request + Response` around ~8.2 KB stays well under OS stack probe thresholds while avoiding multi-megabyte stack frames. Large payloads (`> 2 KiB` up to the `4 MiB` hard cap) seamlessly allocate `body_ext_ptr` via `ffi::alloc`, deterministically freed by `dispose(req)` even on early error returns or async cancellation.

---

## 2.4 Cross-Core False Sharing & MESI Cache-Line Padding (`pool_create_raw`)

False sharing is one of the most destructive multi-core hardware bottlenecks. Suppose Worker 0 on Core 0 increments `worker_conns[0]` (`offset +0`) while Worker 1 on Core 1 increments `worker_conns[1]` (`offset +8`). Even though the two threads never touch the same logical variable, **both 8-byte integers sit inside the same 64-byte cache line**:

```
WITHOUT Padding (False Sharing Disaster — 30-60 ns MESI RFO stall on EVERY increment!):
┌────────────────────────────────────────────────────────────────┐
│ [Core 0: w0 (+0)] [Core 1: w1 (+8)] [Core 2: w2 (+16)] ...     │  <-- 1 shared 64B line!
└────────────────────────────────────────────────────────────────┘
  Core 0 writes -> sends Invalidate (RFO) to Core 1 -> Core 1 stalls -> bounces back!

WITH 64-Byte Cache-Line Stride in kboot_http::pool_create_raw (kboot_http.k:178-190):
┌────────────────────────────────────┐
│ Slot 0 (+0):   nworkers, lock      │  Cache Line 0 (read-mostly)
├────────────────────────────────────┤
│ Slot 1 (+64):  worker 0 active_cnt │  Cache Line 1 (exclusive M-state on Core 0!)
├────────────────────────────────────┤
│ Slot 2 (+128): worker 1 active_cnt │  Cache Line 2 (exclusive M-state on Core 1!)
└────────────────────────────────────┘
```

Look at the real K source in `packages/kboot-http/kboot_http.k:178-190`:

```k
// Cache-line-spaced atomic least-connections pool (slot 0 = meta, slot 1+i = worker i count)
fn pool_create_raw(total_workers: i32) -> u64 {
    var nw = total_workers;
    if nw < 1 { nw = 1; }
    if nw > 64 { nw = 64; }
    let mem = ffi::alloc(65 * 64);                               // 65 dedicated 64-byte cache lines!
    if mem == 0 { return 0; }
    ffi::atomic_store_i64(mem, nw);
    ffi::atomic_store_i64(mem + 8, 0);
    for i in 64 {
        ffi::atomic_store_i64(mem + ((i + 1) * 64) as u64, 0);   // 64-byte stride per worker!
    }
    return mem;
}
```

Each worker's cache line remains in **Modified (M)** state inside its own core's private L1d cache during normal request traffic—zero cross-core coherence bus traffic until another worker occasionally reads least-connections counts during `accept()`.

---

## 2.5 Alignment & Preventing Hardware Split-Locks

On x86-64 CPUs, executing an atomic instruction (`LOCK CMPXCHG`) on an 8-byte word that straddles two 64-byte cache lines (e.g. starting at address `0x...3C`) triggers a **split-lock**: the CPU must assert a global bus lock across every core on the socket (~1,000+ cycles penalty, and Linux kernels can even send `SIGBUS` under `split_lock_detect=fatal`). On ARM64, unaligned exclusives (`LDXR`/`STXR`) trap with an **Alignment Fault (`SIGBUS`)** immediately.

KBoot explicitly enforces 8-byte natural alignment on every static atomic spinlock buffer (for example `packages/kboot-mesh/kboot_mesh.k:233-237`):

```k
var g_mesh_cb_lock_buf: u8[16] = [0; 16];

fn mesh_cb_lock_ptr() -> u64 {
    return (ffi::slice_ptr(g_mesh_cb_lock_buf[..]) + 7) & 0xFFFFFFFFFFFFFFF8;
}
```

Allocating 16 bytes and masking `(ptr + 7) & ~7` guarantees an 8-byte aligned address (`ptr % 8 == 0`) inside the 16-byte buffer regardless of linker data-section packing—guaranteeing zero split-locks on x86-64 and zero alignment traps on ARM64.

---

Next: **[Chapter 3 · Atomics, x86-64 TSO vs ARM64 Weak Ordering & Lock-Free Slabs →](ch03-atomics-memory-ordering-slabs.md)**
