# Chapter 1 · AOT Native Codegen, 237 KB L2 Footprint & iCache Physics

Most backend performance discussions focus on Big-O complexity while ignoring the instruction stream itself. On modern superscalar CPUs (Apple M-series ARM64, AMD Zen 4/5, Intel Golden Cove), a web service that overflows its **L1 instruction cache (L1i)** and **instruction TLB (iTLB)** stalls its front-end fetch/decode pipeline before arithmetic units ever execute a single instruction. This chapter traces what happens from `k build -O3 --lto --cpu=native` to the first `200 OK` (`5.64 ms` cold start), compares direct vs virtual machine code at the assembly level, and explains how to verify iCache behavior with hardware performance counters.

---

## 1.1 Why L1i Cache & iTLB Dominate Web-Service Tail Latency

Every CPU core fetches machine code through a tiny private **L1i cache** (32 KiB on x86-64, 128–192 KiB on Apple Silicon P-cores) backed by an **L1 iTLB** holding only ~64–128 virtual-to-physical page translations (4 KiB pages on Linux x86-64, 16 KiB pages on Apple Silicon macOS).

When a request hops across 40 abstraction layers, proxy stubs, reflection dispatchers, and boxed futures scattered across 20 MB of code pages, two hardware stalls compound:
1. **iTLB miss (~10–40 cycles)**: The CPU must pause instruction fetch to perform a 4-level page-table walk (`PGD -> P4D -> PUD -> PMD -> PTE`) just to translate the next instruction address.
2. **L1i / L2 miss (~12–40 cycles)**: Even after translation, fetching cold instruction cache lines from L3 or DRAM bubbles the 6-to-10-wide superscalar decode front-end.

Compare the instruction and page working set of a single `POST /v1/orders` request across three runtime architectures:

| Runtime Model | Stripped Binary / Hot Code | iTLB Pages Touched (16 KiB / 4 KiB) | Cold Start to `200 OK` | 4T Load RSS (256c + 64 DB) |
| :--- | :---: | :---: | :---: | :---: |
| **JVM / CLR (Spring Boot / ASP.NET)** | 15–60 MB JIT + reflection + proxies | 1,000 – 4,000+ pages | 800 ms – 4 s | 180 – 512 MB |
| **Rust (`axum 0.8 + tokio 1.54 + hyper`)** | `898.6 KB` stripped (`lto="fat"`) | ~56 / ~225 pages | `5.98 ms` | `15.22 MB` RSS (`13.90 MB` phys) |
| **KBoot (`-O3 --lto --cpu=native`)** | **`237.0 KB`** stripped (`~45 KB` hot path) | **~15 / ~60 pages** | **`5.64 ms`** | **`3.97 MB` RSS (`3.63 MB` phys)** |

The entire stripped KBoot executable (`237 KB`) fits inside **15 Apple Silicon 16 KiB pages** (or ~60 Linux 4 KiB pages) and resides **100% inside a single core's L2 cache**—leaving the hot socket->route->validate->SQLite loop (~45 KB) permanently warm inside L1i with virtually zero iTLB evictions.

---

## 1.2 Assembly-Level Devirtualization & Branch Target Buffer (BTB)

Modern CPUs execute instructions speculatively 20–40 cycles ahead of retirement. Compare what hits the CPU front-end for an OOP/trait-object middleware stack versus KBoot's compile-time `const for` dispatch:

```asm
; Dynamic Proxy / Box<dyn Service> Indirect Call (BTB-dependent, blocks inlining):
  ldr  x8, [x0]            ; 1. Load object vtable pointer from heap (potential L1d/L2 miss!)
  ldr  x9, [x8, #0x18]     ; 2. Dependent pointer load: fetch method pointer from vtable
  blr  x9                  ; 3. Indirect branch -> CPU must guess target via Indirect Branch Predictor!
                           ;    Misprediction = 15-20 cycle pipeline flush (~5-7 ns)

; KBoot Compile-Time `const for` Direct Dispatch (0 indirection, fully inlineable by LLVM LTO):
  bl   kboot_routes::create_order   ; Target encoded directly in opcode -> 0-cycle decode resolution
                                    ; With --lto, LLVM inlines the body -> 0 CALL/RET overhead!
```

Every framework extension point in KBoot uses compile-time `const for` over five convention namespaces—never runtime function-pointer tables or dynamic proxies:
- `decorated<Get, namespace kboot_routes>` (HTTP routes & guard pipelines)
- `decorated<CommandHandler, namespace kboot_commands>` & `decorated<QueryHandler, namespace kboot_queries>` (CQRS bus)
- `decorated<Table, namespace kboot_models>` (`@Table` DDL & schema mapping)
- `decorated<Injectable, namespace kboot_services>` & `decorated<Provide, namespace kboot_providers>` (DI graph)
- `decorated<Job, namespace kboot_jobs>` & `decorated<WorkflowDef, namespace kboot_workflows>` (Queues & Sagas)

Because LLVM `--lto` sees the complete call graph in one optimization module, constants from route decorators (`@Throttle(60, 60000)`), field offsets (`fields<T>`), and SQL strings propagate straight through all 4 DDD layers into tight, branch-minimized native code.

---

## 1.3 Anatomy of the `237 KB` Binary & `5.64 ms` Cold Start

Inspecting the Mach-O / ELF segments of a stripped KBoot service (`strip -x`):
- **`__TEXT / .text` (~180 KB)**: Pure-K HTTP/1.1 reactor, Prefix8 router, 128B LUT validator, SHA-256/HMAC/Argon2id/TLS 1.3, SQLite/PG wire engine, and your business handlers—zero C/C++ wrapper glue (`make pure-k-check` enforces `0` `.c`/`.h`/`.cpp` files under `packages/`).
- **`__RODATA / .rodata` (~35 KB)**: `VAL_ASCII_MASK[128]`, `SHA256_K[64]`, SQL literals, and RFC 9457 error strings—zero runtime reflection metadata tables.
- **`__DATA / .bss` (~22 KB)**: Fixed-size static connection/reactor slot tables (zero-filled lazily by the OS via demand-zero pages, consuming 0 bytes on disk).

From `execve()` to the first `HTTP/1.1 200 OK` takes **5.64 ms**:
1. Kernel maps ~15 executable pages (`mmap`, ~0.2 ms) and links only `libc`/`libSystem` + `libsqlite3` (no `libpq`, no OpenSSL initialization, no GC heap reservation).
2. `kboot::bootstrap_app` packs `.env` + OS env into one `root struct Config` arena, initializes SQLite WAL (`PRAGMA journal_mode = WAL; synchronous = NORMAL;`), runs compile-time `@Table` DDL, and executes `@OnStart` hooks in ascending priority order (`GracefulLifecycle.tla`).
3. Listener binds and enters `task_scope()`.

---

## 1.4 Native ISA Codegen (`--cpu=native`), Rebuild Speed & Hardware Profiling

Compiling with `k build -O3 --lto --cpu=native` unlocks host silicon directly:
- **ARM64 (Apple Silicon / AWS Graviton 3/4)**: ARMv8.1 **LSE** single-instruction atomics (`CASAL`, `LDADDAL`), single-cycle `ROR` rotates for SHA-256, 128-bit NEON vectorization for `async_copy_fixed` and JSON scanning.
- **x86-64 (AMD Zen 4 / Intel Sapphire Rapids)**: `BMI1`/`BMI2` (`RORX`, `TZCNT`) and `AVX2` 256-bit byte scanning.
- **Developer loop**: Zero proc-macro crates and zero C build scripts let a full `-O3 --lto` release rebuild finish in **`1.19 s`** (`4.34x` faster than Rust `lto = "fat"` at `5.17 s`).

**Verifying iCache & BTB efficiency on your own hardware**:
```bash
# Linux hardware PMU counters (check L1i miss rate < 0.5% and branch-misses < 1%)
perf stat -e cycles,instructions,L1-icache-load-misses,iTLB-load-misses,branch-misses \
  ./build/orders_api
```

---

Next: **[Chapter 2 · Memory Hierarchy, 64-Byte Cache Lines & False Sharing →](ch02-memory-hierarchy-cache-lines.md)**
