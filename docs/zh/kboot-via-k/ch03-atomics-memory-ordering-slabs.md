# 第 3 章 · 原子操作、x86-64 TSO vs ARM64 弱内存序与无锁 Slab

在 x86-64 笔记本上 100% 通过测试的并发代码，上线 ARM64 服务器（AWS Graviton、Apple Silicon）后经常静默写坏数据。根因不是玄学，而是 **x86-64 全存储序（TSO）** 与 **ARM64 弱内存模型** 的物理差异。本章以 Store-Buffer 石蕊测试切入，汇编级对比 ARM64 LL/SC 与 ARMv8.1 LSE 指令，剖析 KBoot 的两阶段自旋锁与五大原子 Slab 缓存行排布。

---

## 3.1 Store-Buffer 石蕊测试：为什么硬件会重排你的代码

假设共享变量初始 `x = 0, y = 0`，Core 0 与 Core 1 用普通非原子读写并发执行：

```
Core 0                            Core 1
  x = 1;  // 停留在 Core 0 私有      y = 1;  // 停留在 Core 1 私有
          // Store Buffer 中                 // Store Buffer 中
  r1 = y; // 直读 L1d（读到 0！）    r2 = x; // 直读 L1d（读到 0！）

真实硬件输出：r1 == 0 且 r2 == 0 （在 x86-64 与 ARM64 上均会发生！）
```

即便在 x86-64 TSO 上，每个核心都配有私有 **Store Buffer** 以免因等待 MESI RFO 独占权而停顿，导致后续对不同地址的读操作越过写缓冲读到旧值；而在 **ARM64 弱内存序** 下，读-读、读-写、写-写均可能被乱序访存单元自由重排：

| 重排组合 | x86-64（TSO） | ARM64（弱序） | `ffi::atomic_*` 发射的硬件指令 |
| :--- | :---: | :---: | :--- |
| 读→读 / 写→写 | 硬件保序 | **允许重排** | ARM64 `LDAR`（Acquire）/ `STLR`（Release）/ `DMB ISH` |
| 写→读（Store Buffer） | **允许重排** | **允许重排** | x86 `LOCK CMPXCHG`/`MFENCE`；ARM64 `CASAL`/`DMB ISH` |
| 原子 RMW 修改 | `LOCK XADD`/`LOCK CMPXCHG` | 旧版 `LDAXR`+`STLXR` 循环或 ARMv8.1 LSE `CASAL`/`LDADDAL` | `-O3 --lto --cpu=native` 发射单指令 LSE |

---

## 3.2 ARM64 LL/SC 循环 vs ARMv8.1 LSE 单指令原子

对比 `atomic_add_i64` 在 ARM64 开启 `--cpu=native` 前后的真实汇编差异：

```asm
; 旧版 ARMv8.0 LL/SC（高并发多核竞争下易发生独占监控器活锁重试）：
.Lretry:
  ldaxr x8, [x0]           ; 独占加载（标记缓存行保留状态）
  add   x9, x8, x1
  stlxr w10, x9, [x0]      ; 独占存储（期间只要他核碰过该缓存行即失败！）
  cbnz  w10, .Lretry       ; 失败重来，16 核以上互联总线开销飙升

; ARMv8.1+ LSE（Apple Silicon / Graviton 3/4 开启 --cpu=native）：
  ldaddal x1, x8, [x0]     ; 单条 Acquire-Release 硬件原子加，由缓存控制器/互联网格就地完成！
```

LSE 彻底消除独占监控器重试风暴，多核高竞争下延迟降低 **2–4 倍**。

---

## 3.3 Acquire/Release 同步边与 Spin-64-Then-Yield（`tb_lock`）

阻塞式 OS `pthread_mutex_t` 每次陷入内核需经历 `futex()`/`ulock_wait()`（~300–800 ns）和线程调度（~1–3 µs），对仅耗时 10 ns 的临界区极不划算；但无限空转会在超卖核数的容器里饿死被抢占的持锁线程。

`packages/kboot-mesh/kboot_mesh.k:2334-2344` 采用**两阶段混合自旋锁**：

```k
fn tb_lock(tb: TokenBucket) {
    var spins: i64 = 0;
    while !ffi::atomic_cas_i64(tb.ptr, 0, 1) {     // Acquire 屏障：保证看到上一持锁者的全部写入！
        spins += 1;
        if spins > 64 { sleep_ms(0); spins = 0; }   // 自旋 64 次失败后主动让出 CPU 时间片
    }
}

fn tb_unlock(tb: TokenBucket) {
    ffi::atomic_store_i64(tb.ptr, 0);               // Release 屏障：先刷出全部临界区写入再清零锁字！
}
```

- **Happens-Before 同步边**：临界区内的所有写入严格发生在 `atomic_store_i64(tb.ptr, 0)`（Release）之前，与下一核心的 `atomic_cas_i64(tb.ptr, 0, 1)`（Acquire）建立硬件同步，在 ARM64 弱序上零脏读；
- **无竞争成本**：~4–6 ns（1 条 `CASAL` + 1 条 `STLR`），零系统调用。

---

## 3.4 用 64 位单调代际号消除硬件 ABA

固定槽位池存在典型 **ABA 陷阱**（A → B → A' 复用导致滞后线程释放掉新租户连接）。KBoot 在全部共享池与枢纽中强制配对 **64 位单调代际号**（`PgAsyncPool.lease_gen`、`JobQueueLease.lease_epoch`、`WsHub.conn_gen`、`LayeredCache.cache_epoch`）——以每秒 1,000 万次递增也需 **58,494 年** 才会回绕，从物理上彻底消灭 ABA。

---

## 3.5 五大核心原子 Slab 的精确字节与 64B 缓存行映射

| 句柄类型 | 总字节数 | 64B 缓存行数 | 精确 8 字节字偏移映射（`ptr + offset`） | 对应 TLA+ 规约 |
| :--- | :---: | :---: | :--- | :--- |
| **`WorkerPoolControl`**（`kboot_queue.k:1136`） | **48 B** | **1 行** | `[+0]=stopping, [+8]=in_flight, [+16]=claimed, [+24]=completed, [+32]=failed, [+40]=max_concurrency` | `AsyncWorkerPoolDrain.tla` |
| **`Bulkhead`**（`kboot_mesh.k:2042`） | **56 B** | **1 行** | `[+0]=lock, [+8]=max_conc, [+16]=in_flight, [+24]=waiters, [+32]=rejected, [+40]=closed, [+48]=gen` | `AsyncBulkheadIsolation.tla` |
| **`TokenBucket`**（`kboot_mesh.k:2330`） | **64 B** | **1 行** | `[+0]=lock, [+8]=cap_milli, [+16]=refill_per_sec, [+24]=tokens_milli, [+32]=last_refill_ms, [+40]=consumed, [+48]=rejected, [+56]=closed` | `TokenBucketLimiter.tla` |
| **`DiSession`**（`kboot_config.k:1697`） | **192 B** | **3 行** | `[+0]=status, [+8]=depth, [+16]=max_depth, [+24]=resolved, [+32]=overrides, [+40]=closed, [+48..175]=active_stack[16]` | `DiGraphResolution.tla` |
| **`PgAsyncPool`**（`kboot_orm.k:6402`） | **1,088 B** | **17 行** | 头部 `[+0..56]`（`lock, closed, max_conns, active, idle, checkouts, stale_rej, timeouts`）+ 32 槽 × 32B（`state, sock, lease_gen, reserved`） | `PgAsyncPool.tla` |

`WorkerPoolControl`（48 B）、`Bulkhead`（56 B）与 `TokenBucket`（64 B）均严丝合缝落在**单条 64 字节缓存行**内：抢锁 `[+0]` 的那一次缓存装填已把全部负载字带入 L1d，临界区全程 4 周期命中，零二次缓存缺失。

---

下一章：**[第 4 章 · 编译期元编程、零代理 AOP 与 `@Injectable` 依赖注入引擎 →](ch04-comptime-metaprogramming-aop-di.md)**
