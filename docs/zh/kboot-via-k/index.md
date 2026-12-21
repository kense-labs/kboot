# 《KBoot via K》—— 内核剖析、底层硬件物理与形式化并发

本专栏从底层硬件与编译器架构出发，自底向上剖析 **KBoot**（`kense-labs/kboot`）的工程实现：K 自举编译器流水线、CPU 流水线、L1/L2 缓存行、x86-64/ARM64 内存序、操作系统内核态切换、NVMe 写屏障、TCP 字节帧、LLVM AOT 代码生成与 Fail-Closed TLA+ 状态机。全书共 **5 卷 21 独立章节**，每一章都锚定 `packages/*/*.k` 真实源码行号、31 项 Rust 对标实测数据与 `specs/tla/*.tla` 真实不变量。

---

## 硬件延迟阶梯：一切架构取舍的物理原点

后端框架里的每一层抽象，最终都要为芯片、总线与闪存上的物理延迟买单。以下数字贯穿全书 20 章的每一个设计决策：

| 硬件 / 操作系统操作 | 典型延迟 | 相对量级 | KBoot 的对应工程设计 |
| :--- | :---: | :---: | :--- |
| CPU 寄存器 / ALU（`ADD`/`XOR`/`CMP`） | ~0.3 ns（1 周期） | 1x | `checkfree fn`、Prefix8 `u64` 匹配、SHA-256 `a..h` 寄存器态 |
| L1d / L1i 缓存命中（32–64 KiB/核） | ~1 ns（4 周期） | 3x | `VAL_ASCII_MASK`（128 B = 2 缓存行）、`TokenBucket`（64 B = 1 缓存行）、`w[16]` |
| 分支预测失败流水线冲刷 | ~5–7 ns（15–20 周期） | 20x | `checkfree fn` 消除热循环越界分支 + 无分支 `ct_eq` |
| L2 缓存命中（256 KiB–4 MiB） | ~4 ns | 13x | 剥离后整份 `237 KB` KBoot 服务二进制完整落入 L2 缓存 |
| 跨核 MESI RFO（伪共享抖动） | ~30–60 ns | 150x | `pool_create_raw` 用 `(wid + 1) * 64` 字节步长物理隔离每个 Worker 计数器 |
| DRAM 主存未命中 | ~80–100 ns | 300x | 定长 `u8[..N]` 连续布局规避指针追踪；Argon2id 刻意用 `19 MiB` 击穿缓存防 GPU 破解 |
| 用户态 ↔ 内核态系统调用（`read`/`write`） | ~200–500 ns | 1,200x | `carry` 流水线合并（`1.007M rps`）与单 RTT 打包 PG 扩展查询均摊 5–8 倍 |
| OS 线程上下文切换 + TLB 刷新 | ~1–3 µs | 6,000x | `task_scope()` 协作式无栈协程规避每连接 OS 线程 |
| NVMe SSD `fsync` / `F_FULLFSYNC` 屏障 | ~100 µs – 2 ms | 3,000,000x | SQLite WAL 顺序追加 + `synchronous = NORMAL` 消除每事务落盘卡顿 |

---

## 全书 21 章完整目录

### 第一卷 · K 编译器设计、CPU 微架构、内存模型与编译期特化
- **[第 0 章 · K 编译器架构设计与编译流水线全解](ch00-k-compiler-architecture.md)**
- **[第 1 章 · AOT 原生代码生成、237 KB L2 驻留与 iCache 物理](ch01-aot-binary-icache-execution.md)**
- **[第 2 章 · 存储层级、64 字节缓存行、对齐与跨核伪共享](ch02-memory-hierarchy-cache-lines.md)**
- **[第 3 章 · 原子操作、x86-64 TSO vs ARM64 弱内存序与无锁 Slab](ch03-atomics-memory-ordering-slabs.md)**
- **[第 4 章 · 编译期元编程、零代理 AOP 与 `@Injectable` 依赖注入引擎](ch04-comptime-metaprogramming-aop-di.md)**

### 第二卷 · 协程调度、内核 Reactor 与线级网络协议
- **[第 5 章 · 无栈协程、`task_scope()` 与 `using`/`dispose()` 取消展开](ch05-coroutines-task-scope-unwind.md)**
- **[第 6 章 · `kqueue`/`epoll` 事件循环、`carry` 流水线与百万 RPS 系统调用均摊](ch06-kqueue-epoll-keepalive-pipelining.md)**
- **[第 7 章 · Prefix8 单指令路由匹配与编译期守卫管线](ch07-prefix8-routing-and-guards.md)**
- **[第 8 章 · 流式 SSE / Chunked、RFC 1952 Gzip 与 RFC 9457 错误规范](ch08-streaming-gzip-and-problem-detail.md)**

### 第三卷 · 无分支校验与硬件感知密码学
- **[第 9 章 · 分支预测器、`checkfree fn` 与 128B LUT 校验（`95.24M ops/s`）](ch09-branchless-lut-validation-and-codec.md)**
- **[第 10 章 · 时序侧信道、单缓存行 SHA-256、HMAC 中态缓存与 Argon2id](ch10-constant-time-sha256-hmac-argon2id.md)**
- **[第 11 章 · 加固 JWT 声明解析、TOTP 防重放、JWKS 墓碑与 TLS 1.3 双缓冲](ch11-hardened-jwt-totp-jwks-tls13.md)**

### 第四卷 · 战略 DDD、存储引擎物理与纯 K PostgreSQL 协议
- **[第 12 章 · 四层 DDD、编译期 CQRS、`Money`、乐观锁 CAS 与事务外箱](ch12-ddd-cqrs-cas-outbox.md)**
- **[第 13 章 · NVMe WAL 物理、MSB 指针标记、64 槽 LRU 与防漂移迁移](ch13-sqlite-wal-nvme-and-lru-cache.md)**
- **[第 14 章 · 纯 K PostgreSQL v3 线协议、单 RTT 扩展查询与多租户 RLS](ch14-postgres-v3-wire-tls-and-rls.md)**
- **[第 15 章 · 租约分布锁、两阶段配额预扣与代际失效 L1+L2 缓存](ch15-locks-quotas-and-layered-cache.md)**

### 第五卷 · 持久化协作、弹性网格与形式化验证工程
- **[第 16 章 · ACID 任务队列、`lease_epoch` 围栏与 `task_scope()` 协程池](ch16-queues-zombie-fencing-worker-pools.md)**
- **[第 17 章 · 记忆化工作流、六步原子信号协议、Saga 补偿与 AI 预算守卫](ch17-durable-workflows-signals-sagas.md)**
- **[第 18 章 · 双代际熔断器、64B 令牌桶、幂等键与 `WsHub` FD 围栏](ch18-mesh-breakers-bulkheads-realtime.md)**
- **[第 19 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 5 组反例逐帧取证](ch19-tla-methodology-and-counterexamples.md)**
- **[第 20 章 · 五进程竞态风暴、L1 可观测性（`203M ops/s`）与生产排障手册](ch20-race-storms-observability-runbook.md)**

---

开始阅读：**[第 0 章 · K 编译器架构设计与编译流水线全解 →](ch00-k-compiler-architecture.md)**
