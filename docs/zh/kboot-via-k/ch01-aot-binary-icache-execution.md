# 第 1 章 · AOT 原生代码生成、237 KB L2 驻留与 iCache 物理

大多数后端性能讨论停留在时间复杂度层面，却忽略了**指令流本身的硬件物理成本**。在现代超标量乱序 CPU（Apple Silicon ARM64、AMD Zen 4/5、Intel Golden Cove）上，一旦服务热点代码击穿 **L1 指令缓存（L1i）** 与 **指令页表缓存（iTLB）**，前端取指与译码管线就会在算术单元干活之前陷入停顿。本章沿着 `k build -O3 --lto --cpu=native` 到首包 `200 OK`（`5.64 ms` 冷启动）的路径，剖析 `237 KB` 原生二进制为何能在尾延迟上压制重型运行时。

---

## 1.1 为什么指令缓存（L1i / iTLB）决定 Web 服务尾延迟

每个 CPU 核心都配备极小的私有 L1i 缓存（x86-64 典型为 **32 KiB**，Apple Silicon 性能核为 **128–192 KiB**），前端还配有一块仅容纳 64–128 条虚拟地址到物理地址页表映射的 L1 iTLB。

对比单次 `POST /v1/orders` 请求在三类运行时上的热点代码工作集：

| 运行时架构 | 典型热点代码工作集 | 冷启动至首个 `200 OK` | CPU 前端硬件瓶颈 |
| :--- | :---: | :---: | :--- |
| **JVM / CLR（Spring Boot / ASP.NET）** | 15–60 MB（JIT 机器码 + 反射元数据 + 动态代理 + GC 写屏障） | 800 ms – 4 s | 严重 L1i/L2 失效、iTLB 抖动、分层编译抖动、虚调用污染 BTB |
| **通用原生框架（Rust `axum + tokio + hyper + serde`）** | ~900 KB – 6 MB（状态机单态化 + Trait 对象 + 分配器） | ~5.98 ms | 中等 L2/L3 指令压力、`dyn Service` 虚表间接跳转、4 线程压测 RSS `15.22 MB` |
| **KBoot（`k build -O3 --lto --cpu=native`）** | 剥离后总计 **237.0 KB**（热点循环仅 ~40–60 KB） | **5.64 ms** | 整条热路径常驻 L1i + L2；4 线程压测 RSS 仅 `3.97 MB`（dTLB 压力降低 3.83 倍） |

由于 KBoot **零运行时反射表**、**零动态代理生成**、**零 GC 屏障**且 **零 C/C++ 胶水层**（`make pure-k-check` 强检 `packages/` 下 0 个 `.c`/`.h`/`.cpp` 文件），LLVM 全程序链接时优化（`--lto`）能将套接字读取、路由派发、入参校验、CQRS 命令与 SQLite 执行视为单一编译单元联合优化。

---

## 1.2 静态去虚化与分支目标缓冲（BTB）

现代超标量处理器每周期发射 6–10 条指令，依赖前端提前数十个周期预测取指路径。两类函数调用在硬件上的代价天差地别：

- **直接静态调用（`BL symbol` / `CALL rel32`）**：目标地址直接编码在指令操作码中，译码级即可零延迟解析；开启 `--lto` 后，LLVM 可将其直接内联，连栈帧保存（`STP x29, x30`）一并消除。
- **间接虚表调用（`BLR x8` / `CALL [rax + 0x18]`）**：面向对象接口、动态代理与 `Box<dyn Trait>` 中间件塔均依赖间接跳转。CPU 必须等内存读出函数指针才能确认目标，只能赌 **间接分支预测器（IBP / BTB）**。一旦路由或中间件组合变复杂，每次 BTB 预测失误会冲刷 15–20 级流水线（损失 ~5–7 ns），同时彻底阻断 LLVM 跨边界寄存器分配与常量传播。

KBoot 借助编译期 `const for` 扫描五大约定命名空间，将所有框架派发彻底静态去虚化：

```k
// 零函数指针表、零虚表、零堆闭包：
// 1. 路由表：     decorated<Get, namespace kboot_routes>
// 2. CQRS 写模型：decorated<CommandHandler, namespace kboot_commands>
// 3. CQRS 读模型：decorated<QueryHandler, namespace kboot_queries>
// 4. ORM 建表：   decorated<Table, namespace kboot_models>
// 5. DI 依赖图：  decorated<Injectable, namespace kboot_services>
```

编译器展开 `const for` 后直接产出静态直调指令，使得四层 DDD 架构在运行时保持零抽象税。

---

## 1.3 `5.64 ms` 冷启动与 `3.97 MB` 高载 RSS 的内核级拆解

从 `execve("./orders_api")` 到发出首个 `HTTP/1.1 200 OK`，操作系统内核仅经历三步：

1. **映射可执行段（~0.2 ms）**：剥离后的二进制仅 **237–285 KB**，在 macOS ARM64（16 KiB 页）上不足 20 页，在 Linux x86-64（4 KiB 页）上约 60 页；动态链接仅加载 `libc`/`libSystem` 与 `libsqlite3`，无 `libpq`、无 OpenSSL 初始化、无类加载扫描。
2. **`kboot::bootstrap_app`（~1–3 ms）**：
   - 将 `.env` 与环境变量紧凑装入单一 `root struct Config` Arena（避免逐键 `malloc`）；
   - 打开 SQLite WAL 并按编译期 `fields<T>` 自动执行 `@Table` DDL；
   - 按优先级升序运行 `@OnStart` 钩子（`GracefulLifecycle.tla`：任一失败直接中止，监听端口永不暴露）。
3. **就绪服务（总计 ~5.64 ms）**：在 4 线程、256 并发连接 + 64 数据库连接的实测负载下，进程物理内存仅 **3.63 MB（RSS 3.97 MB）**，工作集几乎完全落入 L3 缓存，极大减少 dTLB 未命中与多级页表遍历。

---

## 1.4 宿主指令集特化（`--cpu=native`）与 `1.19 s` LTO 重编

启用 `-O3 --lto --cpu=native` 后，LLVM 直接面向宿主微架构发射专用指令：
- **ARM64（Apple Silicon / Graviton 3/4）**：单指令 LSE 原子操作（`CASAL`/`LDADDAL` 替代 LL/SC 循环）、硬件循环右移 `ROR` 加速 SHA-256 `rotr(x, k)`、128 位 NEON 向量拷贝加速请求/JSON 扫描；
- **x86-64（Zen 4 / Sapphire Rapids）**：`BMI1`/`BMI2`（`RORX`/`TZCNT`）与 `AVX2` 向量化扫描；
- **开发迭代效率**：因为没有过程宏依赖树和 C/C++ 编译脚本，KBoot 完整 `-O3 --lto` 发布重编仅需 **1.19 秒**（比同级 Rust `lto = "fat"` 的 `5.17 秒` 快 4.34 倍）。

---

下一章：**[第 2 章 · 存储层级、64 字节缓存行、对齐与跨核伪共享 →](ch02-memory-hierarchy-cache-lines.md)**
