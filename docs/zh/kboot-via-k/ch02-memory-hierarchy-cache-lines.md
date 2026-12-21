# 第 2 章 · 存储层级、64 字节缓存行、对齐与跨核伪共享

CPU 主频二十年前就已触顶，决定现代后端吞吐上限的是**内存带宽与缓存行流量**。一次 L3 失效穿透到 DRAM 主存（~80–100 ns）会让一颗 3.5 GHz 核心空转 **300+ 个时钟周期**——这段时间本足以执行 ~1,500 条算术指令。本章剖析 KBoot 如何编排内存布局，让热路径数据常驻 L1d/L2 缓存行、消除指针追踪、根治跨核 MESI 伪共享并杜绝硬件 Split-Lock。

<!-- KB_LAB:cache_line -->

---

## 2.1 空间局部性、硬件预取器与 `u8[..N]` 连续布局

CPU 读取地址 `0x1004` 的 1 个字节时，内存控制器并不会只取 1 字节，而是搬运整块 **64 字节缓存行**（`0x1000..0x103F`；Apple Silicon M 系列 L2 一致性粒度为 128 字节）。同时，CPU 的 **L1/L2 步长硬件预取器（Stride Prefetcher）** 会在检测到等距线性访问（如 `+224 B`, `+224 B`）时，提前把后续缓存行拉入缓存。

对比遍历 1,000 条订单时堆装箱运行时与 KBoot 定长值结构体的硬件访问模式：

```
堆字符串 / 装箱运行时（随机指针追踪 —— 硬件预取器完全失效）：
  Array[i] ──▶ Order* (DRAM 失效 #1) ──▶ id: String* (DRAM 失效 #2)
                                     └──▶ email: String* (DRAM 失效 #3)

KBoot 定长值结构体（连续紧凑数组 —— 100% 命中硬件步长预取）：
  struct Order（约 224 字节 = 3.5 条缓存行，零指针跳转！）
  ┌──────────┬───────────────┬──────────────┬─────────┬───────────────┐
  │ id[..63] │ email[..127]  │ amount_cents │ version │ updated_at_ms │
  └──────────┴───────────────┴──────────────┴─────────┴───────────────┘
```

- **零分配器元数据**：无 16 字节对象头、无每字符串 8 字节 `malloc` 块头、无 GC 写屏障卡表标记；
- **UTF-8 安全截断**：`kboot_ddd::clip` 与 `kboot_config::clip_utf8` 按 `(s[end] & 0xC0) == 0x80` 回退，绝不劈裂多字节中文字符。

---

## 2.2 Arena 紧凑池（`root struct Config`）对比零散堆分配

对于确实需要承载变长键值的顶层容器（如 `.env` 配置），为每个键单独 `malloc` 会把几十个短字符串撒在十几个 4 KiB 虚拟页里。`kboot_config::Config` 采用 K 的 `root struct` 单一 Arena 布局：

```
Config (root struct)
├── entries: ConfigEntry[>..<]   -> [{ key: u8[..127], val_off: i64, val_len: i64 }, ...]
├── arena:   u8[>..]             -> 单块连续 UTF-8 字节池（"KSpace8080true..."）
└── index:   i64[>..<]           -> 2 的幂次开放寻址哈希表（-1 为空槽）
```

所有配置值共享连续虚拟页，读取走线性探测索引并零拷贝切片 `arena[val_off..val_off + val_len]`；热重载覆写旧键时通过 `config_compact_arena` 线性压缩碎片。

---

## 2.3 栈内联快路径 + 溢出堆 Slab（`Request` 与 `Response`）

在 `packages/kboot-http/kboot_http.k:5238-5288` 中，`Request`（约 4.5 KB）与 `Response`（约 3.7 KB）采用**栈上定长内联缓冲 + 按需溢出堆指针**的双层结构：

```k
struct Request {
    method: u8[16] = [0; 16],       method_len: i32 = 0,
    path: u8[256] = [0; 256],       path_len: i32 = 0,
    query: u8[256] = [0; 256],      query_len: i32 = 0,
    remote_ip: u8[64] = [0; 64],    auth: u8[256] = [0; 256],
    org_id: u8[64] = [0; 64],       project_id: u8[64] = [0; 64],
    traceparent: u8[64] = [0; 64],  mtls_cn: u8[64] = [0; 64],
    param0: u8[128] = [0; 128],     param_buf: u8[256] = [0; 256],
    raw_hdrs: u8[1024] = [0; 1024], raw_hdrs_len: i32 = 0,
    body: u8[2048] = [0; 2048],     body_len: i32 = 0,       // 内联快路径：零 malloc！
    body_ext_ptr: u64 = 0,          body_ext_len: i64 = 0,   // 超 2 KiB 溢出，由 dispose() 释放
    ...
}
```

为何选择 2 KiB 请求内联 + 3 KiB 响应内联？
1. **常驻 L1d 栈顶**：活跃线程栈顶的 8–16 KiB 几乎 100% 驻留在 L1d 缓存（~1 ns）。99% 以上的 JSON API 报文小于 2 KiB，整条请求生命周期**零 `malloc`/`free`、零全局分配器锁竞争**；
2. **大报文安全溢出与栈保护页安全**：`Request + Response` 总计 ~8.2 KB，远离操作系统栈溢出风险；超过 2 KiB（上限 4 MiB）时透明切到 `body_ext_ptr`，离开 `using` 作用域（含早退或异步取消）由 `dispose(req)` 确定性释放。

---

## 2.4 跨核伪共享与 MESI 64 字节步长填充（`pool_create_raw`）

伪共享（False Sharing）是多核扩展性的隐形杀手：如果 Core 0 上的 Worker 0 递增 `worker_conns[0]`（偏移 `+0`），同时 Core 1 上的 Worker 1 递增 `worker_conns[1]`（偏移 `+8`），尽管两线程逻辑上毫不相干，但两个 8 字节整数落在**同一条 64 字节缓存行**里：

```
未填充（伪共享灾难 —— 每次递增触发 30-60 ns 跨核 MESI RFO 失效乒乓！）：
┌────────────────────────────────────────────────────────────────┐
│ [Core 0: w0 (+0)] [Core 1: w1 (+8)] [Core 2: w2 (+16)] ...     │  <-- 共用同一 64B 缓存行！
└────────────────────────────────────────────────────────────────┘

kboot_http::pool_create_raw 的 64 字节缓存行隔离（kboot_http.k:178-190）：
┌────────────────────────────────────┐
│ Slot 0 (+0):   nworkers, lock      │  Cache Line 0（只读元数据）
├────────────────────────────────────┤
│ Slot 1 (+64):  worker 0 active_cnt │  Cache Line 1（Core 0 独占 M 态！）
├────────────────────────────────────┤
│ Slot 2 (+128): worker 1 active_cnt │  Cache Line 2（Core 1 独占 M 态！）
└────────────────────────────────────┘
```

查看 `packages/kboot-http/kboot_http.k:178-190` 真实实现：

```k
fn pool_create_raw(total_workers: i32) -> u64 {
    var nw = total_workers;
    if nw < 1 { nw = 1; }
    if nw > 64 { nw = 64; }
    let mem = ffi::alloc(65 * 64);                               // 65 条独立 64 字节缓存行！
    if mem == 0 { return 0; }
    ffi::atomic_store_i64(mem, nw);
    ffi::atomic_store_i64(mem + 8, 0);
    for i in 64 {
        ffi::atomic_store_i64(mem + ((i + 1) * 64) as u64, 0);   // 每个 Worker 独占 64B 步长！
    }
    return mem;
}
```

正常处理流量期间，每个 Worker 的计数行稳定保持在各自 L1d 的 **Modified（M）独占态**，跨核一致性总线零乒乓流量。

---

## 2.5 自然对齐与硬件 Split-Lock 防护

在 x86-64 上，对跨两条 64 字节缓存行的 8 字节地址执行原子指令（`LOCK CMPXCHG`）会触发 **Split-Lock 全局总线锁**，导致全芯片所有核心停顿 1,000+ 周期（Linux 内核在 `split_lock_detect=fatal` 下甚至直接发 `SIGBUS`）；在 ARM64 上，未对齐的原子独占指令（`LDXR`/`STXR`）会直接触发硬件对齐异常崩溃。

KBoot 对所有静态原子自旋锁缓冲区强制做 8 字节向上对齐（如 `packages/kboot-mesh/kboot_mesh.k:233-237`）：

```k
var g_mesh_cb_lock_buf: u8[16] = [0; 16];

fn mesh_cb_lock_ptr() -> u64 {
    return (ffi::slice_ptr(g_mesh_cb_lock_buf[..]) + 7) & 0xFFFFFFFFFFFFFFF8;
}
```

分配 16 字节并通过 `(ptr + 7) & ~7` 取整，无论链接器如何排布数据段，锁地址永远满足 `ptr % 8 == 0`，在 x86-64 与 ARM64 上彻底杜绝 Split-Lock 与对齐陷阱。

---

下一章：**[第 3 章 · 原子操作、x86-64 TSO vs ARM64 弱内存序与无锁 Slab →](ch03-atomics-memory-ordering-slabs.md)**
