# 第 3 章 · 原子操作、x86-64 TSO vs ARM64 弱内存序与无锁 Slab

在 x86 笔记本上“跑得好好的”并发代码，部署到 ARM64 服务器（AWS Graviton、Apple Silicon）后常常莫名其妙破坏数据。根源在于 **x86-64 实现强内存序（TSO）**，而 **ARM64 采用弱内存模型（Weak Memory Model）**：除非显式插入硬件内存屏障，否则乱序执行引擎与写缓冲（Store Buffer）会自由重排互不依赖的访存指令。本章将 CPU 内存模型直接映射到 KBoot 的 5 个核心原子 Slab 句柄。

---

## 3.1 x86-64 TSO 与 ARM64 弱内存序的硬件差异

| 内存重排风险 | x86-64（TSO）硬件行为 | ARM64（弱序）硬件行为 | KBoot `ffi::atomic_*` 底层保障 |
| :--- | :--- | :--- | :--- |
| 读-读 / 写-写重排 | 硬件自动保序 | **允许重排** | 发射 Acquire（`LDAR`）/ Release（`STLR`）或 `DMB ISH` |
| 写-读重排（Store Buffer） | **允许重排**（本地写尚在写缓冲，后续读可越过） | **允许重排** | `atomic_cas_i64` 发射 `LOCK CMPXCHG`（x86）/ `CASAL`（ARM64） |
| 原子 RMW 修改 | `LOCK XADD` / `LOCK CMPXCHG` 排空写缓冲 | ARMv8.1+ LSE 单指令 `LDADDAL` / `CASAL`（`--cpu=native`） | 在 Graviton3 / Apple Silicon 上消除旧版 LL/SC 软重试循环 |

在 ARM64 宿主上开启 `-O3 --lto --cpu=native` 时，LLVM 直接将 `ffi::atomic_cas_i64` / `atomic_add_i64` 降级为 ARMv8.1 **LSE 单条硬件原子指令（`CASAL`、`LDADDAL`）**，高竞争场景下延迟比传统 `LDAXR`/`STLXR` 循环降低 2–4 倍。

---

## 3.2 两阶段自旋退避（Spin-64-Then-Yield）对比内核 Futex

阻塞式 `pthread_mutex_t` 每次陷入内核需经历 `futex()`/`ulock_wait()` 系统调用（~300–800 ns）和线程切换（~1–3 µs）。对于仅耗时 ~10 ns 的临界区（如更新 `TokenBucket` 余额），直接进内核睡眠的开销是业务本身的 100 倍；但死循环空转又会在超卖核数的容器里饿死持锁线程。

KBoot 采用 **64 次自旋 + 让出时间片** 的混合锁（`packages/kboot-mesh/kboot_mesh.k:2334-2344`）：

```k
fn tb_lock(tb: TokenBucket) {
    var spins: i64 = 0;
    while !ffi::atomic_cas_i64(tb.ptr, 0, 1) {
        spins += 1;
        if spins > 64 { sleep_ms(0); spins = 0; }   // 超过 64 次自旋即主动让出 CPU
    }
}

fn tb_unlock(tb: TokenBucket) {
    ffi::atomic_store_i64(tb.ptr, 0);               // Release 语义存储，保证临界区写入对后继核可见
}
```

- **无竞争快路径**：单条 `CASAL`（~4–6 ns），零系统调用；
- **短竞争**：在 64 次自旋内接管，无需内核介入；
- **持锁者被抢占**：超过 64 次立刻 `sleep_ms(0)` 交出时间片，避免活锁与功耗空烧。

---

## 3.3 用 64 位单调代际号根治硬件 ABA 问题

无锁池与固定槽位表普遍存在 **ABA 隐患**：线程 1 读到 `slot[3]` 指向 `sock = 17`（状态 A）后被抢占；线程 2 关闭 `sock = 17`、把 `slot[3]` 分配给新连接又关闭并复位；线程 1 恢复后按旧快照释放 `slot[3]`，直接误伤新连接。

KBoot 在全部共享池与枢纽中强制为槽位绑定 **64 位单调递增代际号**（`PgAsyncPool.lease_gen`、`JobQueueLease.lease_epoch`、`WsHub.conn_gen`、`LayeredCache.cache_epoch`）。即便以每秒 1,000 万次速率递增，64 位整数也需 **58,494 年** 才会回绕，从物理上彻底封死 ABA。

---

## 3.4 KBoot 五大核心原子 Slab 的精确字节与缓存行映射

每个可跨 `task_scope()` 协程按值传递的并发句柄都只封装一个 8 字节 `ptr: u64` 并实现 `fn dispose(h: Handle&)`：

| 句柄类型 | 总字节数 | 缓存行数（64B） | 精确 8 字节字偏移映射（`ptr + offset`） | 对应 TLA+ 规约 |
| :--- | :---: | :---: | :--- | :--- |
| **`WorkerPoolControl`**（`kboot_queue.k:1136`） | **48 B** | **1 行** | `[+0]=stopping, [+8]=in_flight, [+16]=claimed, [+24]=completed, [+32]=failed, [+40]=max_concurrency` | `AsyncWorkerPoolDrain.tla` |
| **`Bulkhead`**（`kboot_mesh.k:2042`） | **56 B** | **1 行** | `[+0]=lock, [+8]=max_conc, [+16]=in_flight, [+24]=waiters, [+32]=rejected, [+40]=closed, [+48]=gen` | `AsyncBulkheadIsolation.tla` |
| **`TokenBucket`**（`kboot_mesh.k:2330`） | **64 B** | **1 行** | `[+0]=lock, [+8]=cap_milli, [+16]=refill_per_sec, [+24]=tokens_milli, [+32]=last_refill_ms, [+40]=consumed, [+48]=rejected, [+56]=closed` | `TokenBucketLimiter.tla` |
| **`DiSession`**（`kboot_config.k:1697`） | **192 B** | **3 行** | `[+0]=status, [+8]=depth, [+16]=max_depth, [+24]=resolved, [+32]=overrides, [+40]=closed, [+48..175]=active_stack[16]` | `DiGraphResolution.tla` |
| **`PgAsyncPool`**（`kboot_orm.k:6402`） | **1,088 B** | **17 行** | 头部 `[+0..56]`（`lock, closed, max_conns, active, idle, checkouts, stale_rej, timeouts`）+ 32 槽 × 32B（`state, sock, lease_gen, reserved`） | `PgAsyncPool.tla` |

`WorkerPoolControl`（48 B）、`Bulkhead`（56 B）与 `TokenBucket`（64 B）各自严格落在**单条 64 字节 CPU 缓存行**内：获取 `[+0]` 自旋锁的那一次缓存行装填，已经顺带把全部状态字段拉进了 L1d，临界区内的所有读写均以 4 周期命中，零二次缓存缺失。

---

下一章：**[第 4 章 · 编译期元编程、零代理 AOP 与 `@Injectable` 依赖注入引擎 →](ch04-comptime-metaprogramming-aop-di.md)**
