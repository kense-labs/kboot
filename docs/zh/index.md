# KBoot 文档总览

欢迎来到 **KBoot**（`kense-labs/kboot`）官方文档中心——专为 [K 编程语言](https://github.com/kense-labs/klang) 打造的 100% 纯 K 全栈 Web、领域驱动设计（DDD）与微服务框架。

本中心所有文档均以纯 Markdown 编写，既可在 GitHub 直接阅读，也通过与 `klang` 一致的 KUI 文档站生成器（[`docs/site/build.py`](site.md)）构建为中英双语静态站点。

## 选择你的学习路线

文档按**由浅入深**编排：新手入门与 K 标准库参考排在最前，随后是实战教材与子组件手册，最硬核的底层硬件剖析（《KBoot via K》）位于进阶篇。

| 阶段 / 目标 | 推荐入口 | 你将掌握与构建的内容 |
|---|---|---|
| **1. 入门 · 10 分钟跑通** | [10 分钟快速上手](quickstart.md) | 克隆验证、`kboot doctor`、`kboot new`、声明 `@Table`/`@Post` 并启动 `kboot dev` 热重载 |
| **2. 基础 · K 标准库参考** | [核心与集合](stdlib/core-strings-collections.md) · [OS/时间/JSON](stdlib/os-time-json-encoding.md) · [异步/网络/FFI](stdlib/async-net-crypto-ffi.md) | 系统查阅 K 语言数组/切片、`std`/`dictionary`/`os`/`time`/`json`/`base64`/`regex`/`tasks`/`net`/`crypto`/`tls`/`ffi` 核心 API 及与 KBoot 的分工边界 |
| **3. 实战 · 全栈开发** | [KBoot 完整教材（9 章）](tutorial.md) | 从 `import kboot.prelude;` 和 DDD 建模出发，一路贯穿 ORM、队列、工作流 Saga、WebSocket、Inertia v2 与微服务网格 |
| **4. 核心能力 · 原生数学形式化验证** | [01 安全阶梯与契约](formal-verification/safety-ladder-contracts.md) · [02 循环递归与高级证明](formal-verification/loops-recursion-and-advanced.md) · [03 三阶段门禁与 CI](formal-verification/k-verify-gate-and-ci.md) · [04 KBoot 内核与 TLA+ 双轨](formal-verification/kboot-formal-architecture.md) | 零外部依赖纯 K 内置定理证明器（`k verify` / `k claims`）、8 级安全阶梯（`checkfree`/`abortfree`/`total`/`nowrap`）、`requires`/`ensures`/`struct invariant`、零可信基 Houdini、有界浮点、三阶段门禁与离线验签，以及 KBoot 全 12 子包 38 个 `checkfree fn` 内核 |
| **5. 演练 · 可运行项目** | [5 个实战示例小项目](examples.md) | `orders_api`、`taskboard_realtime`、`payout_saga`、`saas_console` 与 5 进程 `kpm_cluster`，附全量高亮 K 源码 |
| **6. 查阅 · 模块 API 手册** | [全部 13 个子组件参考](#全部-13-个子组件参考) | 逐包查阅装饰器、核心结构体、函数签名与分布式并发安全不变量 |
| **7. 验收 · TLA+ 并发验证与性能** | [34 套 TLA+ 形式化验证](verification.md) · [16 项纯 K 基准](benchmarks.md) | 34 套 TLC 2.19 形式化规约、6 场 5 进程并发风暴实测以及 16 项纯 K 微基准 |
| **8. 进阶 · 底层硬件内核** | [《KBoot via K》深度专栏（5 卷 21 章）](kboot-via-k/index.md) | 比肩《CLR via C#》的编译器与硬件专著：K 自举编译器设计、237 KB L2 驻留、64B 缓存行与伪共享、TSO/ARM64 原子序、百万 RPS 流水线、单缓存行 SHA-256、NVMe WAL、PG v3 单 RTT 线协议与 34 套 TLA+ 反例取证 |

## 架构设计与矢量图解

- [交互式原理实验室（6 套实时模拟器）](interactive-labs.md) — 借鉴《K, Byte by Byte》风格，动手实操 64B 缓存行与伪共享、Prefix8 单寄存器路由、协程取消 LIFO 展开、128B LUT 校验、TLA+ 租约围栏与 K 原生三阶段数学证明门禁。
- [架构设计与第一性原理 DDD](architecture.md) — 四项不可妥协的工程不变量、四层 DDD 结构、5 大编译期约定命名空间以及 K 语言内存工程最佳实践。
- [7 张架构图解中心](diagrams.md) — 覆盖 13 包分层、编译期命名空间、HTTP Reactor、事务外箱、任务队列与 Saga、5 进程微服务网格及 TLA+ 矩阵（原生深浅色适配）。

## 全部 13 个子组件参考

| 架构层级 | 子包名称 | 模块名 | 核心职责 |
|---|---|---|---|
| **总装配层** | [`kboot`](packages/kboot.md) | `kboot` / `kboot.prelude` | 应用配置、`bootstrap_app`、`serve_app`、`maintenance_tick`、无前缀装饰器总导出 |
| **零依赖内核** | [`kboot-ddd`](packages/kboot-ddd.md) | `kboot_ddd` | `@BoundedContext`、`@Aggregate`、防溢出 `Money`、`AggregateMeta` CAS、`UnitOfWork`、`EventCollector`、`Specification`、`@Policy` |
| **零依赖内核** | [`kboot-config`](packages/kboot-config.md) | `kboot_config` | `.env` + 环境变量分层、启动期 Fail-Fast `ConfigReport`、脱敏 JSON 日志、O(1) Prometheus 指标与直方图、`@Traced` AOP |
| **安全与编解码** | [`kboot-auth`](packages/kboot-auth.md) | `kboot_auth` | 纯 K SHA-256、中态缓存 HMAC/PBKDF2、严格 HS256 JWT + 多密钥轮换、仅存哈希 API Key、PAT、CSRF、OAuth 2.1 PKCE、签名 URL、RBAC |
| **安全与编解码** | [`kboot-validation`](packages/kboot-validation.md) | `kboot_validation` | 编译期 `@Required`/`@Email`/`@Slug`/`@Uuid`/`@PublicUrl`/`@Sensitive`、128B LUT、零宏 `fields<T>` JSON/表单编解码、`Patch<T>`、RFC 422 |
| **Web 与持久化** | [`kboot-http`](packages/kboot-http.md) | `kboot_http` | 512 并发 Keep-Alive HTTP/1.1 Reactor 与客户端、特异性排序 `@Get`/`@Post`、`@Middleware`、`@Throttle`、OpenAPI 3.1.0、ETag 304、SSE |
| **Web 与持久化** | [`kboot-orm`](packages/kboot-orm.md) | `kboot_orm` | 直连 `extern "sqlite3"`（256 连接池、64 槽 LRU 缓存）+ 纯 K PG v3、`@Table` 自动建表、Savepoint、防漂移迁移、Outbox、TTL 缓存、分布式锁 |
| **实时与全栈** | [`kboot-realtime`](packages/kboot-realtime.md) | `kboot_realtime` | RFC 6455 WebSocket 握手与帧收发、`WsHub` 房间广播、`PresenceRegistry`、Redis RESP2 客户端、`WakeHub` 环形缓冲 SSE |
| **实时与全栈** | [`kboot-inertia`](packages/kboot-inertia.md) | `kboot_inertia` | 原生 Inertia.js v2 服务端协议（`X-Inertia`、`409 Conflict` 版本刷新、`Partial-Data`/`Partial-Except`、错误包、防 XSS HTML 外壳） |
| **异步与长流程** | [`kboot-queue`](packages/kboot-queue.md) | `kboot_queue` | `@Job`、`@Scheduled` 5 字段 Cron、单调 `lease_epoch` 围栏、`enqueue_unique`、父子任务链、批次、指数退避与死信重放 |
| **异步与长流程** | [`kboot-workflow`](packages/kboot-workflow.md) | `kboot_workflow` | `@WorkflowDef`、记忆化 `wf_step`、`BEGIN IMMEDIATE` 原子信号等待/投递、持久化休眠、Saga 补偿保护与终态不可变 |
| **网格与工具** | [`kboot-mesh`](packages/kboot-mesh.md) | `kboot_mesh` | `@Service`、`@RpcEndpoint`、租约 `ServiceRegistry`、`CircuitBreaker` 熔断器、JSON RPC 客户端、跨进程 `Idempotency-Key`、签名 Outbox→Webhook 中继 |
| **网格与工具** | [`kboot-cli`](packages/kboot-cli.md) | `kboot_cli` | `kboot dev`（`kpm` 热重载、`kboot.dev.kcl` 多服务编排、内置 Round-Robin 代理）、`dev:*`、`new`、`make:*` DDD 生成器、`doctor` |
