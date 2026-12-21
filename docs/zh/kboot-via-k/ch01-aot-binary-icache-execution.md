# 第 1 章 · AOT 原生代码生成、237 KB L2 驻留与 iCache 物理

大多数后端性能讨论停留在算法复杂度层面，却忽略了**机器指令流本身的物理带宽**。在现代超标量乱序 CPU（Apple M 系列 ARM64、AMD Zen 4/5、Intel Golden Cove）上，一旦热点代码溢出了 **L1 指令缓存（L1i）** 与 **指令页表缓存（iTLB）**，前端取指与译码管线就会在算术单元干活前陷入空转。本章从 `k build -O3 --lto --cpu=native` 追踪至首个 `200 OK`（`5.64 ms`），在汇编级对比静态直调与虚表跳转，并给出硬件 PMU 实测验证方法。

---

## 1.1 为什么 L1i 与 iTLB 决定 Web 服务尾延迟

每个 CPU 核心只配有一块极小的私有 **L1i 缓存**（x86-64 为 32 KiB，Apple Silicon 性能核为 128–192 KiB）与仅容纳 64–128 项页表映射的 **L1 iTLB**（Linux x86-64 为 4 KiB 页，Apple Silicon macOS 为 16 KiB 页）。当单笔请求在 20 MB 代码页里跨 40 层代理与反射跳转时，两类硬件停顿会叠加爆发：
1. **iTLB 失效（~10–40 周期）**：取指前端暂停，触发硬件四级页表遍历（`PGD -> P4D -> PUD -> PMD -> PTE`）；
2. **L1i / L2 失效（~12–40 周期）**：冷指令缓存行从 L3 或 DRAM 搬运，直接让 6–10 发射宽度的译码器冒泡。

对比一笔 `POST /v1/orders` 请求在三类运行时上的硬件代码工作集：

| 运行时架构 | 剥离后体积 / 热点代码 | 触达 iTLB 页数（16 KiB / 4 KiB） | 冷启动至 `200 OK` | 4 线程高载 RSS（256c + 64 DB） |
| :--- | :---: | :---: | :---: | :---: |
| **JVM / CLR（Spring Boot / ASP.NET）** | 15–60 MB JIT + 反射 + 动态代理 | 1,000 – 4,000+ 页 | 800 ms – 4 s | 180 – 512 MB |
| **Rust（`axum 0.8 + tokio 1.54 + hyper`）** | `898.6 KB`（`lto="fat"`） | ~56 / ~225 页 | `5.98 ms` | `15.22 MB` RSS（`13.90 MB` 物理） |
| **KBoot（`-O3 --lto --cpu=native`）** | **`237.0 KB`**（热点循环仅 ~45 KB） | **~15 / ~60 页** | **`5.64 ms`** | **`3.97 MB` RSS（`3.63 MB` 物理）** |

整份剥离后的 KBoot 服务二进制（`237 KB`）仅占 **15 张 Apple Silicon 16 KiB 页**，100% 落入单核 L2 缓存，热路径（~45 KB）常驻 L1i，几乎零 iTLB 淘汰。

---

## 1.2 汇编级静态去虚化与分支目标缓冲（BTB）

对比传统动态代理 / `Box<dyn Service>` 与 KBoot 编译期 `const for` 在 CPU 前端的真实机器码差异：

```asm
; 动态代理 / Box<dyn Service> 间接调用（强依赖 BTB，阻断跨边界内联）：
  ldr  x8, [x0]            ; 1. 从堆加载对象虚表指针（可能触发 L1d/L2 失效！）
  ldr  x9, [x8, #0x18]     ; 2. 串行依赖加载：从虚表取出目标函数指针
  blr  x9                  ; 3. 间接跳转 -> 赌间接分支预测器（IBP/BTB），猜错冲刷 15-20 级流水线（~5-7 ns）

; KBoot 编译期 `const for` 静态直调（零指针跳转，LLVM LTO 可彻底内联）：
  bl   kboot_routes::create_order   ; 目标地址直编在指令字中 -> 译码级 0 周期解析
                                    ; 开启 --lto 后 LLVM 直接内联函数体 -> 连 CALL/RET 栈帧一并消除！
```

KBoot 的全部扩展点（路由 `kboot_routes`、CQRS `kboot_commands`/`kboot_queries`、模型 `kboot_models`、DI `kboot_services`/`kboot_providers`、任务与工作流 `kboot_jobs`/`kboot_workflows`）均走编译期 `const for` 展开，LLVM `--lto` 可把四层 DDD 架构整体折叠为扁平紧凑的原生代码。

---

## 1.3 `237 KB` 二进制段构成与 `5.64 ms` 冷启动解剖

剥离后（`strip -x`）的 Mach-O / ELF 各段分布：
- **`__TEXT / .text`（~180 KB）**：纯 K HTTP/1.1 Reactor、Prefix8 路由、128B LUT、SHA-256/HMAC/Argon2id/TLS 1.3、SQLite/PG 线协议与业务代码（`make pure-k-check` 强检 `0` 个 C/C++ 文件）；
- **`__RODATA / .rodata`（~35 KB）**：`VAL_ASCII_MASK[128]`、`SHA256_K[64]`、SQL 常量与 RFC 9457 错误文本，零运行时反射元数据表；
- **`__DATA / .bss`（~22 KB）**：静态槽位表由操作系统按需零页映射，磁盘占用 0 字节。

从 `execve()` 到首个 `200 OK` 仅耗时 **5.64 ms**：内核映射 ~15 页并仅动态链接 `libc`/`libSystem` + `libsqlite3`（无 `libpq`、无 OpenSSL 初始化、无 GC 堆预留）→ `kboot::bootstrap_app` 单次 Arena 装载配置、初始化 SQLite WAL、建表并按优先级执行 `@OnStart`（`GracefulLifecycle.tla`）→ 绑定端口进入 `task_scope()`。

---

## 1.4 宿主 ISA 特化（`--cpu=native`）、极速重编与 PMU 实测

- **ARM64（Apple Silicon / AWS Graviton 3/4）**：发射 ARMv8.1 **LSE** 单指令原子（`CASAL`/`LDADDAL`）、单周期 `ROR` 与 128 位 NEON 向量化拷贝；
- **x86-64（Zen 4 / Sapphire Rapids）**：发射 `BMI1`/`BMI2`（`RORX`/`TZCNT`）与 `AVX2` 扫描；
- **研发迭代**：无过程宏依赖树，完整 `-O3 --lto` 发布重编仅 **`1.19 s`**（比 Rust `lto="fat"` 的 `5.17 s` 快 4.34 倍）。

在 Linux 上用硬件 PMU 实测指令缓存与分支命中率：
```bash
perf stat -e cycles,instructions,L1-icache-load-misses,iTLB-load-misses,branch-misses \
  ./build/orders_api
```

---

下一章：**[第 2 章 · 存储层级、64 字节缓存行、对齐与跨核伪共享 →](ch02-memory-hierarchy-cache-lines.md)**
