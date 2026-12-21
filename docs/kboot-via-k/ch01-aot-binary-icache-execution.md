# Chapter 1 · AOT Native Codegen, 237 KB L2 Footprint & iCache Physics

Most backend performance discussions focus on algorithms while ignoring the instruction stream itself. On modern superscalar CPUs (Apple M-series ARM64, AMD Zen 4/5, Intel Golden Cove), a web service that blows through its **L1 instruction cache (L1i)** and **instruction TLB (iTLB)** stalls its front-end decode pipeline before arithmetic units ever execute. This chapter traces what happens from `k build -O3 --lto --cpu=native` to the first `200 OK` response (`5.64 ms` cold start) and explains why KBoot's stripped `237 KB` binary beats larger native runtimes on tail latency.

---

## 1.1 Why Instruction Cache (L1i / iTLB) Dominates Web Service Latency

Every CPU core fetches machine instructions through a tiny, dedicated L1i cache (typically **32 KiB** on x86-64, **128–192 KiB** on Apple Silicon P-cores) backed by an L1 iTLB holding ~64–128 virtual-to-physical 4 KiB/16 KiB page translations.

Compare the instruction working set of a single `POST /v1/orders` request across three runtime architectures:

| Runtime Model | Typical Hot Code Working Set | Cold Start to `200 OK` | Front-End CPU Bottlenecks |
| :--- | :---: | :---: | :--- |
| **JVM / CLR (Spring Boot / ASP.NET)** | 15–60 MB (JIT bytecode + reflection + proxies + GC barriers) | 800 ms – 4 s | Heavy L1i/L2 misses, iTLB thrashing, JIT warm-up tier transitions, virtual call BTB pollution |
| **Generic Native (Rust `axum + tokio + hyper + serde`)** | ~900 KB – 6 MB (monomorphized futures + trait objects + allocator) | ~5.98 ms | Moderate L2/L3 instruction pressure, `dyn Service` vtable indirect jumps, `15.22 MB` 4T RSS |
| **KBoot (`k build -O3 --lto --cpu=native`)** | **237.0 KB** stripped total (`~40–60 KB` hot loop!) | **5.64 ms** | Entire hot path stays resident in L1i + L2; `3.97 MB` 4T RSS (3.83x lower dTLB footprint) |

Because KBoot compiles **zero runtime reflection metadata**, **zero runtime proxy generators**, **zero GC write barriers**, and **zero C/C++ wrapper glue** (`make pure-k-check` enforces `0` `.c`/`.h`/`.cpp` files under `packages/`), LLVM Link-Time Optimization (`--lto`) sees the entire program—from socket `read_async` through `dispatch_routes_guarded`, `bind_and_validate`, `dispatch_command`, and `sqlite3_step`—as a single optimization unit.

---

## 1.2 Static Devirtualization & the Branch Target Buffer (BTB)

Modern CPUs execute 6–10 instructions per cycle out-of-order by speculatively fetching instructions dozens of cycles ahead. Two branch structures behave radically differently in hardware:

- **Direct Static Call (`BL symbol` / `CALL rel32`)**: Target address is encoded inside the instruction opcode itself. The CPU front-end resolves the target during decode with **0 cycle penalty**—and with `--lto`, LLVM often inlines the callee completely, eliminating stack frame setup (`STP x29, x30`, `SUB sp`) altogether.
- **Indirect Virtual Call (`BLR x8` / `CALL [rax + 0x18]`)**: Used by OOP interfaces, Java/C# dynamic proxies, and Rust `Box<dyn Trait>` middleware towers. The CPU cannot know the target until the vtable pointer loads from memory, forcing reliance on the **Indirect Branch Predictor (IBP) / BTB**. Under diverse route tables or heterogeneous middleware stacks, BTB mispredictions flush 15–20 pipeline stages (~5–7 ns each) and block LLVM from cross-boundary register allocation.

KBoot eliminates indirect dispatch on every hot path via K's compile-time `const for` over `namespace` scopes:

```k
// Zero function-pointer tables, zero vtables, zero heap closures:
// 1. Routes:     decorated<Get, namespace kboot_routes>
// 2. CQRS Write: decorated<CommandHandler, namespace kboot_commands>
// 3. CQRS Read:  decorated<QueryHandler, namespace kboot_queries>
// 4. Models:     decorated<Table, namespace kboot_models>
// 5. DI Graph:   decorated<Injectable, namespace kboot_services>
```

At specialization time, every `const for` unrolls into direct static `CALL` instructions. LLVM LTO then propagates constants across route matching, middleware guards, JSON parsing, and domain validation—turning a 4-layer DDD architecture into flat machine code with zero architectural tax.

---

## 1.3 Anatomy of the `5.64 ms` Cold Start & `3.97 MB` Load RSS

Trace the exact OS kernel events from `execve("./orders_api")` to the first `HTTP/1.1 200 OK`:

1. **`mmap` Executable Segments (~0.2 ms)**: Because the stripped ELF/Mach-O binary is only **237–285 KB**, the kernel maps fewer than twenty 16 KiB pages (macOS ARM64) or ~60 4 KiB pages (Linux x86-64). Dynamic link resolution touches only `libc` / `libSystem` and `libsqlite3` (no `libpq`, no OpenSSL/BoringSSL init, no JVM classloader).
2. **`kboot::bootstrap_app` (~1–3 ms)**:
   - Loads `.env` + OS environment variables into a single `root struct Config` arena (1 contiguous allocation, zero per-key `malloc`).
   - Opens the SQLite WAL file and creates `@Table` DDL via compile-time `fields<T>` inspection (zero ORM classpath scanning).
   - Executes `@OnStart` hooks in ascending priority order (`GracefulLifecycle.tla`: if any hook fails, the process aborts before `bind()`/`listen()` ever opens the TCP port).
3. **Listener Ready (~5.64 ms total)**: Binds the listening socket and enters `task_scope()`. Under a live 4-thread load of 256 concurrent connections + 64 database connections, physical footprint stays at **3.63 MB physical / 3.97 MB RSS**—fitting comfortably inside a single modern CPU's L3 cache and keeping **dTLB misses near zero**.

---

## 1.4 Native CPU ISA Targeting (`--cpu=native`) & `1.19 s` LTO Rebuilds

Passing `-O3 --lto --cpu=native` lets LLVM emit host-specific hardware instructions automatically:
- **ARM64 (Apple Silicon / AWS Graviton 3/4)**: LSE single-instruction atomics (`CASAL`, `LDADDAL` instead of LL/SC loops), `ROR` hardware rotate instructions for SHA-256 `rotr(x, k)`, NEON 128-bit vector copies for `async_copy_fixed` and JSON scanning.
- **x86-64 (Zen 4 / Sapphire Rapids)**: `BMI1`/`BMI2` (`RORX`, `TZCNT`), `AVX2` vectorized `memchr`/`memcpy` inside header and JSON scanners.
- **Developer velocity**: Because KBoot has zero proc-macro crate graphs and zero C/C++ build scripts, a full release `-O3 --lto` rebuild completes in **1.19 s** (4.34x faster than the equivalent Rust `lto = "fat"` rebuild at `5.17 s`).

---

Next: **[Chapter 2 · Memory Hierarchy, 64-Byte Cache Lines & False Sharing →](ch02-memory-hierarchy-cache-lines.md)**
