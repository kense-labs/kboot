# 《KBoot via K》 — Internals, Hardware Mechanics & Formal Concurrency

This monograph dissects **KBoot** (`kense-labs/kboot`) from the compiler and metal up: the self-hosted K compiler pipeline, CPU pipelines, L1/L2 cache lines, x86-64/ARM64 memory ordering, OS syscalls, NVMe WAL barriers, TCP wire frames, LLVM AOT code generation, and fail-closed TLA+ state machines. Every chapter across all **5 Parts · 21 Chapters** is anchored to real source lines in `packages/*/*.k`, real numbers from the 31-metric Rust head-to-head benchmark suite, and real invariants in `specs/tla/*.tla`.

---

## Hardware Latency Ladder: Why Every Design Choice Exists

Every abstraction in a backend framework ultimately pays for physical electrons moving across silicon, copper, or flash. Keep this latency hierarchy in mind throughout all 20 chapters:

| Hardware / OS Operation | Typical Latency | Relative Scale | Where KBoot Exploits It |
| :--- | :---: | :---: | :--- |
| CPU register / ALU (`ADD`, `XOR`, `CMP`) | ~0.3 ns (1 cycle) | 1x | `checkfree fn`, Prefix8 `u64` match, SHA-256 `a..h` registers |
| L1d / L1i cache hit (32–64 KiB/core) | ~1 ns (4 cycles) | 3x | `VAL_ASCII_MASK` (128 B = 2 lines), `TokenBucket` (64 B = 1 line), `w[16]` SHA-256 |
| Branch misprediction pipeline flush | ~5–7 ns (15–20 cycles) | 20x | Eliminated in hot loops via `checkfree fn` + branchless `ct_eq` |
| L2 cache hit (256 KiB–4 MiB) | ~4 ns | 13x | Entire `237 KB` stripped KBoot binary fits inside L2 cache |
| Cross-core MESI RFO (false sharing) | ~30–60 ns | 150x | Eliminated in `pool_create_raw` via `(wid + 1) * 64`-byte stride |
| DRAM main memory miss | ~80–100 ns | 300x | Avoided by contiguous `u8[..N]` AoS; *exploited* by Argon2id `19 MiB` |
| User <-> Kernel syscall (`read`/`write`) | ~200–500 ns | 1,200x | Amortized 8x by pipelined `carry` (`1.007M rps`) & packed PG Extended Query |
| OS thread context switch + TLB spill | ~1–3 µs | 6,000x | Avoided by `task_scope()` cooperative stackless coroutines |
| NVMe SSD `fsync` / `F_FULLFSYNC` barrier | ~100 µs – 2 ms | 3,000,000x | Amortized by SQLite WAL `synchronous = NORMAL` sequential append |

---

## Complete 21-Chapter Reading Map

### Part I · K Compiler Design, CPU Microarchitecture, Memory Model & Specialization
- **[Chapter 0 · K Compiler Architecture & Compilation Pipeline](ch00-k-compiler-architecture.md)**
- **[Chapter 1 · AOT Native Codegen, 237 KB L2 Footprint & iCache Physics](ch01-aot-binary-icache-execution.md)**
- **[Chapter 2 · Memory Hierarchy, 64-Byte Cache Lines & False Sharing](ch02-memory-hierarchy-cache-lines.md)**
- **[Chapter 3 · Atomics, x86-64 TSO vs ARM64 Weak Ordering & Lock-Free Slabs](ch03-atomics-memory-ordering-slabs.md)**
- **[Chapter 4 · Compile-Time Metaprogramming, Zero-Proxy AOP & `@Injectable` DI](ch04-comptime-metaprogramming-aop-di.md)**

### Part II · Coroutines, OS Reactor & Wire-Level Networking
- **[Chapter 5 · Stackless Coroutines, `task_scope()` & `using`/`dispose()` Unwind](ch05-coroutines-task-scope-unwind.md)**
- **[Chapter 6 · `kqueue`/`epoll` Reactor, Pipelined `carry` & 1M RPS Syscall Amortization](ch06-kqueue-epoll-keepalive-pipelining.md)**
- **[Chapter 7 · Prefix8 Single-Instruction Routing & Compile-Time Guard Pipelines](ch07-prefix8-routing-and-guards.md)**
- **[Chapter 8 · Streaming SSE/Chunked, RFC 1952 Gzip & RFC 9457 `ProblemDetail`](ch08-streaming-gzip-and-problem-detail.md)**

### Part III · Branchless Validation & Hardware-Aware Cryptography
- **[Chapter 9 · Branch Prediction, `checkfree fn` & 128B LUT Validation (`95.24M ops/s`)](ch09-branchless-lut-validation-and-codec.md)**
- **[Chapter 10 · Timing Side Channels, 1-Cache-Line SHA-256, HMAC Midstate & Argon2id](ch10-constant-time-sha256-hmac-argon2id.md)**
- **[Chapter 11 · Hardened JWT Parsing, TOTP Replay Fencing, JWKS & TLS 1.3 Rotation](ch11-hardened-jwt-totp-jwks-tls13.md)**

### Part IV · Strategic DDD, Storage Engine Physics & Wire-Level PostgreSQL
- **[Chapter 12 · 4-Layer DDD, Compile-Time CQRS, `Money`, CAS & Transactional Outbox](ch12-ddd-cqrs-cas-outbox.md)**
- **[Chapter 13 · NVMe WAL Physics, Pointer Tagging, 64-Slot LRU & Drift-Checked Migrations](ch13-sqlite-wal-nvme-and-lru-cache.md)**
- **[Chapter 14 · Pure-K PostgreSQL v3 Wire Protocol, Single-RTT Extended Query & RLS](ch14-postgres-v3-wire-tls-and-rls.md)**
- **[Chapter 15 · Lease-Fenced Locks, Two-Phase Quotas & Epoch-Invalidated L1+L2 Cache](ch15-locks-quotas-and-layered-cache.md)**

### Part V · Durable Coordination, Resilient Mesh & Formal Verification
- **[Chapter 16 · ACID Job Queues, `lease_epoch` Fencing & `task_scope()` Worker Pools](ch16-queues-zombie-fencing-worker-pools.md)**
- **[Chapter 17 · Memoized Workflows, 6-Step Atomic Signals, Sagas & AI Budget Guards](ch17-durable-workflows-signals-sagas.md)**
- **[Chapter 18 · Dual-Epoch Breakers, 64B Token Buckets, Idempotency & `WsHub` FD Fencing](ch18-mesh-breakers-bulkheads-realtime.md)**
- **[Chapter 19 · Fail-Closed TLA+ / TLC 2.19 Methodology & 5 Real Counterexample Forensics](ch19-tla-methodology-and-counterexamples.md)**
- **[Chapter 20 · Multi-Process Race Storms, L1 Observability (`203M ops/s`) & Ops Runbook](ch20-race-storms-observability-runbook.md)**

---

Start reading: **[Chapter 0 · K Compiler Architecture & Compilation Pipeline →](ch00-k-compiler-architecture.md)**
