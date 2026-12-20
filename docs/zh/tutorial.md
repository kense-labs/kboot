# KBoot 从零到集群完整实战教材（9 章系统课程）

> 这套教材不是 API 列表的机械搬运，而是一门循序渐进的工程实战课程：从编译期零反射的心智模型出发，逐章叠加 HTTP 鉴权校验、DDD 聚合与事务外箱、可观测性、实时 WebSocket 与 Inertia v2、持久化队列与 Saga 工作流，最终落地 5 进程真实微服务集群与 TLA+ 形式化验证。

<!-- KB_SCROLLY_TUTORIAL -->

## 课程路线图（三篇九章）

### 第一篇：框架心智、Web 防护与 DDD 建模

| 章节 | 核心主题 | 关键组件与工程交付 | 配套实战项目 |
| :--- | :--- | :--- | :--- |
| [第 1 章：心智模型与 5 大命名空间](tutorial/ch01-mental-model.html) | 编译期 `const for` 零反射、`kboot.prelude`、`root struct` 与尾随代码块铁律 | `kboot` · 内存零端口集成测试 | `orders_api` |
| [第 2 章：HTTP 路由、JWT 轮换与 128B LUT 校验](tutorial/ch02-http-validation.html) | Prefix8 路由、7 道请求管线、`JwtKeyRing`、RBAC/ACL、`Patch<T>`、`@PublicUrl` | `kboot-http` · `kboot-auth` · `kboot-validation` | `orders_api` · `saas_console` |
| [第 3 章：DDD 领域建模、值对象与工作单元](tutorial/ch03-ddd-modeling.html) | `EntityId` / `Money`、`DomainError` 映射、`SpecResult`、`AggregateMeta`、`UnitOfWork` | `kboot-ddd` · `@EventListener` | `orders_api` · `taskboard_realtime` |

### 第二篇：持久化引擎、生产可观测性与实时全栈

| 章节 | 核心主题 | 关键组件与工程交付 | 配套实战项目 |
| :--- | :--- | :--- | :--- |
| [第 4 章：ORM 引擎、迁移校验、CAS 与事务外箱](tutorial/ch04-orm-transactions.html) | SQLite WAL 64 槽 LRU / PG v3、`QueryBuilder`、`db_cas_version`、Outbox、分布锁 | `kboot-orm` · `OptimisticLock.tla` · `OutboxRelay.tla` | `orders_api` · `saas_console` |
| [第 5 章：配置审计、自动脱敏日志与 Prometheus](tutorial/ch05-config-observability.html) | `ConfigReport` Fail-Fast、8 类凭据自动脱敏、`@Traced`、`Metrics` + 直方图 | `kboot-config` · `/metrics` 告警阈值 | `saas_console` |
| [第 6 章：实时协同与 Inertia.js v2](tutorial/ch06-realtime-inertia.html) | RFC 6455 防 CSWSH、`WsHub` 代际围栏、`PresenceRegistry`、`WakeHub` SSE、Inertia 局部重载 | `kboot-realtime` · `kboot-inertia` · `WsHubLifecycle.tla` | `taskboard_realtime` · `saas_console` |

### 第三篇：可靠异步编排与多进程微服务网格

| 章节 | 核心主题 | 关键组件与工程交付 | 配套实战项目 |
| :--- | :--- | :--- | :--- |
| [第 7 章：持久化队列、租约围栏、父子链与 Cron](tutorial/ch07-queues-cron.html) | `@Job`、`enqueue_unique`、`lease_epoch` 围栏、`enqueue_chain_next`、DLQ 重放、`@Scheduled` | `kboot-queue` · `JobQueueLease.tla` · `JobChainHandoff.tla` | `orders_api` · `payout_saga` |
| [第 8 章：记忆化工作流、原子信号与逆序 Saga](tutorial/ch08-workflows-saga.html) | `@WorkflowDef`、`wf_step` 崩溃重放、零丢唤醒信号、`wf_sleep`、幂等逆序补偿 | `kboot-workflow` · `WorkflowSignal.tla` | `payout_saga` |
| [第 9 章：微服务网格、熔断幂等与 5 进程集群](tutorial/ch09-mesh-cluster.html) | 服务发现、三态 `CircuitBreaker`、围栏 `Idempotency-Key`、事件收件箱、`kboot.dev.kcl` | `kboot-mesh` · `kboot-cli` · `CircuitBreaker.tla` · `IdempotencyInbox.tla` | `kpm_cluster` |

## 推荐学习与实操路径

- **最快上手路径（30 分钟）**：[10 分钟快速上手](quickstart.html) -> [第 1 章](tutorial/ch01-mental-model.html) -> [第 2 章](tutorial/ch02-http-validation.html) -> 运行 `make test-examples`。
- **后端架构师路径（2 小时）**：[第 3 章](tutorial/ch03-ddd-modeling.html) -> [第 4 章](tutorial/ch04-orm-transactions.html) -> [第 7 章](tutorial/ch07-queues-cron.html) -> [第 8 章](tutorial/ch08-workflows-saga.html) -> [第 9 章](tutorial/ch09-mesh-cluster.html) -> [TLA+ 形式化验证](verification.html)。
- **全栈实时产品路径（1 小时）**：[第 2 章](tutorial/ch02-http-validation.html) -> [第 5 章](tutorial/ch05-config-observability.html) -> [第 6 章](tutorial/ch06-realtime-inertia.html) -> 浏览 [5 个实战项目源码](examples.html)。

## 一键运行全部配套示例验证

```bash
# 校验纯 K 约束 + 跑通全部 13 子包测试 + 4 个独立实战项目测试
make pure-k-check && make test && make test-examples
```

准备好了？直接从 **[第 1 章：KBoot 心智模型、零反射与 5 大命名空间](tutorial/ch01-mental-model.html)** 开始！
