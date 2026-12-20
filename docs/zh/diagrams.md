# KBoot 架构图解中心

以下 7 张高清矢量架构图均由 `docs/diagrams/generate_diagrams.py` 统一生成，并自动产出原生深色模式 SVG（非滤镜反色）。点击任意图解或「放大查看」即可全屏检视细节。

## 1. 13 包无环分层架构

展示从零内部依赖的 `kboot-ddd` / `kboot-config` 出发，经由安全校验、ORM、HTTP Reactor、实时推送、持久化队列/工作流与微服务网格严格单向向上装配进 `kboot` 总装配包的完整依赖图。

[![13 包无环分层架构](../diagrams/svg/zh/kboot-layered-architecture.svg)](../diagrams/svg/zh/kboot-layered-architecture.svg)

## 2. 编译期约定命名空间与零反射展开

展示一行 `import kboot.prelude;` 如何解锁无前缀装饰器，由 K 编译器 `const for` 在编译期静态展开 `kboot_models`、`kboot_routes`、`kboot_listeners`、`kboot_jobs` 与 `kboot_workflows`。

[![编译期约定命名空间](../diagrams/svg/zh/compile-time-namespaces.svg)](../diagrams/svg/zh/compile-time-namespaces.svg)

## 3. 纯 K HTTP/1.1 Keep-Alive Reactor 请求管线

完整追踪一次 HTTP 请求如何穿越 512 连接 Reactor、单遍解析器、Prefix8 路由、128 字节 LUT 校验、64 槽 LRU SQLite 语句缓存与周期运维时钟。

[![HTTP/1.1 Keep-Alive Reactor 请求管线](../diagrams/svg/zh/request-reactor-pipeline.svg)](../diagrams/svg/zh/request-reactor-pipeline.svg)

## 4. DDD 乐观锁 CAS、UnitOfWork 与事务外箱

演示 `db_cas_version` 与 `flush_uow_outbox` 如何在同一 ACID 事务中消除更新丢失与幻影事件，并经由租约围栏中继器以 HMAC-SHA256 签名可靠投递至下游收件箱。

[![DDD 乐观锁与事务外箱](../diagrams/svg/zh/ddd-uow-outbox.svg)](../diagrams/svg/zh/ddd-uow-outbox.svg)

## 5. 持久化任务队列与检查点工作流 / Saga 引擎

并列展示 `kboot-queue`（单调 `lease_epoch` 围栏、父子任务链、批次、死信重放、Cron）与 `kboot-workflow`（`wf_step` 记忆化、`BEGIN IMMEDIATE` 原子信号唤醒、持久化休眠与 Saga 补偿）的核心状态机。

[![任务队列与工作流 Saga 引擎](../diagrams/svg/zh/queue-workflow-saga.svg)](../diagrams/svg/zh/queue-workflow-saga.svg)

## 6. 5 进程 `kpm` 微服务网格与 `kboot dev` 集群

展示由 `kboot.dev.kcl` 编排的 `3 × ledger-svc + 2 × gateway-svc` 真实 5 进程集群拓扑、服务注册发现、Round-Robin 故障转移、熔断恢复以及 6 场并发竞态风暴。

[![5 进程微服务网格](../diagrams/svg/zh/mesh-kpm-cluster.svg)](../diagrams/svg/zh/mesh-kpm-cluster.svg)

## 7. 9 套 TLA+ / TLC 2.19 形式化验证矩阵

汇总 `specs/tla/` 下全部 9 套形式化规约的归属子包、核心安全不变量以及 `anchors.sh` → TLC 穷举检验 → 突变体杀伤的 Fail-Closed 流水线。

[![TLA+ 形式化验证矩阵](../diagrams/svg/zh/tla-verification-matrix.svg)](../diagrams/svg/zh/tla-verification-matrix.svg)
