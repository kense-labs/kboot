# 《KBoot via K》：运行时内核、内存布局与形式化并发深度剖析

> *“只有在真正看懂抽象层之下的字节排布、状态机迁移与故障交错路径后，工程师才能在生产高并发下驾驭一个框架。”*
>
> **覆盖范围**：全部 13 个纯 K 子包（`packages/kboot*`）、34 套 TLA+ / TLC 2.19 形式化规约（`specs/tla/`）、真实 5 进程 `kpm` 并发竞态风暴以及 16 项纯 K 微基准。  
> **配套阅读**：日常 API 速查见 [13 个子组件手册](../packages/kboot.md)；动手跟练见 [9 章实战教材](../tutorial.md)。

---

## 为什么写作《KBoot via K》

绝大多数框架文档都在讲 **API 表面**：“加上装饰器 X，调用函数 Y，看到 `200 OK`”。这种文档在本地 demo 阶段够用，但一进真实生产就会露出软肋——当某个工作进程发生网络抖动、过期 `ACK` 覆盖新租约、迟到的超时响应误杀刚进入 `HalfOpen` 的熔断探针、滚动发布截断在途 HTTP/1.1 Keep-Alive 连接，或者一次未捕获的取消把携带未决事务的 PostgreSQL 连接放回连接池污染下一个租户时，仅靠“会调 API”根本无从排障。

**《KBoot via K》** 遵循 Jeffrey Richter《CLR via C#》的硬核技术写作传统与第一性原理，用四条硬标准贯穿全书：

1. **先立心智模型，再见语法代码**：每一章先摆出迫使框架做出该设计的硬件、操作系统、编译器或分布式一致性约束——你会彻底理解*为什么* KBoot 零运行时反射、*为什么* `Request` 内嵌 2,048 字节栈缓冲再配 `body_ext_ptr` 溢出 Slab、*为什么* `PgAsyncTxGuard` 在 `ROLLBACK` 失败时必须把连接标脏并驱逐。
2. **拒绝黑盒，字节级与编译期透明解剖**：逐字段画出定长结构体、`root struct` 与原子 Slab 的精确字节偏移（`[0]..[56]`），还原 `const for`、`decorated<D, ...>` 与 `wrap { await next() }` 在编译期展开后的等价代码，并逐字节拆解 HTTP/1.1、PostgreSQL v3、TLS 1.3、RFC 6455 WebSocket 与 RFC 1952 Gzip 线协议帧。
3. **反例先行 + TLA+ 故障轨迹回放**：每个并发原语都从“朴素实现会在哪一步崩溃”讲起，随后对照 KBoot 真实源码围栏与 TLC 2.19 反例状态链，用数学与代码双重闭环证明缺陷如何被彻底消灭。
4. **全书符号与源码实时同步校验**：本专栏引用的每一个 `kboot_*::symbol` 与源码行号都在本地 KAct CI（`make ci-kact` -> `docs/site/verify_apis.py`）中自动校验，确保 **0 过期 API、0 断链、0 幻觉符号**。

---

## KBoot 的五条架构公理

阅读第一卷之前，请先记住这五条贯穿全框架的第一性原理——后续所有子系统都由它们推导而出：

| 公理 | 架构抉择 | 可量化工程收益 |
| :--- | :--- | :--- |
| **1. 零运行时反射** | 路由、建表 DDL、校验、`@Injectable` 依赖注入、`@Traced`/`@Timed`/`@AuditLog` AOP、队列、工作流与 OpenAPI 3.1 全部由 `const for` + `decorated<D, ...>` + `fields<T>` 在编译期展开。 | macOS ARM64 Strip 体积 **~240 KB**；Prefix8 路由 **80.13M ops/s**；零冷启动类路径扫描。 |
| **2. 确定性内存与 RAII** | 以定长栈字符串（`u8[..N]`）、`root struct` 紧凑 Arena、无锁原子 Slab 与 LIFO `using var` / `dispose()` 守卫取代垃圾回收器。 | 零 GC 停顿；P99 尾延迟稳定；无论正常返回、早退还是 `await` 中途取消，事务/连接/租约 100% 确定性释放。 |
| **3. 异步优先 + 显式 `*Sync`** | 主装饰器（`@Get`、`@CommandHandler`、`@Job`、`@WorkflowDef`、`@OnStart`、`@Provide`）默认面向 `async fn` 与 `task_scope()` 结构化并发；同步逃生口统一以 `*Sync` 明确标识。 | 默认非阻塞高并发，同时在类型系统层面彻底隔离阻塞调用边界。 |
| **4. 100% 纯 K 安全内核** | `packages/` 下强制 `0` 个 `.c`/`.h`/`.cpp` 文件（`make pure-k-check`）；安全热路径由 K 编译器静态证明零越界（`checkfree fn`）。 | macOS / Linux / Windows 一次编译一致行为，零 OpenSSL / libsodium 胶水债。 |
| **5. Fail-Closed 形式化验证** | 所有有状态并发协议均与源码行号锚定（`anchors.sh`）、锁定不变量摘要（`.frozen`）、经 TLC 2.19 开启死锁检测与 100% 动作覆盖穷举校验，并经突变体击杀验证。 | **34 套 TLA+ 规约** + 真实 5 进程 `kpm` 竞态压测 + 协议模糊测试（`make test-fuzz`）+ 持久压测（`make test-soak`）。 |

---

## 全书五部曲导航（5 卷 · 18 个深度章节）

| 卷次 | 主题 | 核心解剖内容（共 18 章） | 精讲的 TLA+ 规约 |
| :--- | :--- | :--- | :--- |
| **[第一卷](part1-runtime-memory-metaprogramming.md)** | **执行引擎、内存模型与编译期元编程** | **第 1–4 章**：从 `.k` 源码到 `<500KB` 原生二进制（TCC JIT vs Clang AOT）、`u8[..N]` / `root struct` / 原子 Slab 字节布局、`const for` 与 `wrap { await next() }` 展开真相、`@Injectable` 编译期 DI 与活动栈环检测、`task_scope()` 与 `using`/`dispose()` 取消栈展开 | `DiGraphResolution`、`AsyncTaskCancelDispose`、`GracefulLifecycle` |
| **[第二卷](part2-network-protocols-security.md)** | **网络 Reactor、线协议栈与纯 K 密码学内核** | **第 5–8 章**：Prefix8 编译期路由（`80.13M ops/s`）、512 并发 Keep-Alive 流水线与在途排空、`AsyncSseStream` / `AsyncChunkedStream`、RFC 1952 Gzip 与 16 MiB 防炸弹、RFC 9457 `ProblemDetail`、128B 位掩码 LUT（`32.11M ops/s`）、`checkfree fn ct_eq`、64 槽 HMAC Midstate、Argon2id、RFC 6238 TOTP 防重放、多算法 JWKS 与 TLS 1.3 双缓冲热轮换 | `AsyncKeepAliveDrain`、`AsyncServerShutdownDrain`、`TotpReplayGuard`、`JwksKeyRotation`、`TlsCertRotation` |
| **[第三卷](part3-ddd-persistence-engine.md)** | **战略 DDD、CQRS 总线与双引擎持久化** | **第 9–12 章**：四层 DDD 与控制器零 DB 铁律、`dispatch_command`/`dispatch_query`、`Money` 与 `AggregateMeta` CAS、UoW + 事务外箱、SQLite3 WAL 与 64 槽 LRU 语句缓存（`4.08M qps`）、纯 K PG v3 线协议（`SSLRequest`、SCRAM-SHA-256、扩展查询 `pg_exec_params_async`）、`PgAsyncPool`、`PgAsyncTxGuard`、`FORCE RLS`、分布式锁与 L1+L2 多级缓存 | `OptimisticLock`、`OutboxRelay`、`NestedTxSavepoint`、`MigrationLedger`、`UpgradeRollback`、`PgTlsHandshake`、`PgAsyncPool`、`PgAsyncTxGuard`、`TenantPoolIsolation`、`DistributedLock`、`QuotaReservation`、`LayeredCacheInvalidation` |
| **[第四卷](part4-queues-workflows-mesh.md)** | **持久化队列、记忆化工作流与微服务网格** | **第 13–15 章**：`lease_epoch` 僵尸围栏、父子任务链原子交接、`JobLeaseGuard` 取消释放、`task_scope()` 并发 `run_worker_pool` 排空、记忆化 `wf_step`、零丢唤醒 `BEGIN IMMEDIATE` 信号、Saga 逆序补偿与 AI 预算围栏、三态 `CircuitBreaker`、`Bulkhead`、`TokenBucket` 令牌守恒、全抖动重试、跨进程幂等键与 `WsHub` | `JobQueueLease`、`JobChainHandoff`、`AsyncJobLeaseCancel`、`AsyncWorkerPoolDrain`、`WorkflowSignal`、`WorkflowBudgetCancel`、`CircuitBreaker`、`AsyncFanoutTimeout`、`AsyncBulkheadIsolation`、`TokenBucketLimiter`、`IdempotencyInbox`、`StreamConsumerOffset`、`WsHubLifecycle` |
| **[第五卷](part5-formal-verification-production.md)** | **34 套 TLA+ 形式化证明、反例法证与生产排障** | **第 16–18 章**：Fail-Closed TLC 验证工程（行号锚点、`.frozen`、突变体击杀）、5 个真实高危并发 Bug 的 TLC 反例轨迹复盘、5 进程 `kpm` 竞态风暴解剖、协议模糊测试与持久压测、W3C `traceparent` + `SpanGuard` + OTLP + Prometheus 观测体系与生产排障手册 | 全部 34 套规约矩阵 + 5 份反例深度法证 |

---

## 推荐阅读路径

- **首次构建生产 KBoot 服务**：优先精读 **第一卷** 与 **第三卷**——掌握内存所有权、编译期装配、CQRS 边界与事务/连接池不变量，即可规避 90% 的隐蔽并发与内存问题。
- **架构评审、安全审计与企业 GA 验收**：重点精读 **第二卷（第 8 章）** 与 **第五卷**——完整核查密码学边界（`checkfree fn`、Argon2id、TOTP、JWKS、TLS 1.3）、TLA+ 反例轨迹以及 5 进程真实集群实测数据。
- **边读边跑**：本专栏中的每一项结论都可以在本地终端用 `make ci-kact`、`make verify`、`make test-soak`、`make test-fuzz` 与 `make bench` 一键复现。

立即进入 **[第一卷 · 执行引擎、内存模型与编译期元编程 →](part1-runtime-memory-metaprogramming.md)**
