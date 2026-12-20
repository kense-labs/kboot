# 5 个可运行实战示例项目（覆盖全部 13 个子模块）

KBoot 仓库内置 **4 个独立可编译/可测试的全栈小项目** + **1 套 5 进程真实操作系统微服务集群**，合起来覆盖全部 13 个纯 K 子模块，且全部由 `make test-examples` 与 `make test-kpm-race` 持续回归验证。

## 全景覆盖矩阵

| # | 项目目录 | 核心定位 | 覆盖子模块 | 验证命令 | 源码浏览 |
| :-: | :--- | :--- | :--- | :--- | :--- |
| 1 | `examples/orders_api/` | 声明式 DDD 订单 API 服务 | `kboot` · `kboot-ddd` · `kboot-config` · `kboot-auth` · `kboot-validation` · `kboot-http` · `kboot-orm` · `kboot-queue` | `cd examples/orders_api && k test --locked` | [main.k](../../examples/orders_api/main.k.html) · [test](../../examples/orders_api/tests/test_orders_api.k.html) |
| 2 | `examples/taskboard_realtime/` | 实时协同任务看板（WS + SSE + Inertia v2） | `kboot-realtime` · `kboot-inertia` · `kboot-ddd` · `kboot-orm` · `kboot-validation` · `kboot-http` | `cd examples/taskboard_realtime && k test --locked` | [main.k](../../examples/taskboard_realtime/main.k.html) · [test](../../examples/taskboard_realtime/tests/test_taskboard.k.html) |
| 3 | `examples/payout_saga/` | 跨境支付工作流、任务链与熔断幂等 | `kboot-workflow` · `kboot-queue` · `kboot-mesh` · `kboot-auth` · `kboot-orm` | `cd examples/payout_saga && k test --locked` | [main.k](../../examples/payout_saga/main.k.html) · [test](../../examples/payout_saga/tests/test_payout_saga.k.html) |
| 4 | `examples/saas_console/` | SaaS 控制面（密钥轮换、RBAC、Patch、CAS、Inertia v2） | `kboot-config` · `kboot-auth` · `kboot-validation` · `kboot-orm` · `kboot-inertia` · `kboot-http` | `cd examples/saas_console && k test --locked` | [main.k](../../examples/saas_console/main.k.html) · [test](../../examples/saas_console/tests/test_saas_console.k.html) |
| 5 | `tests/kpm_cluster/` | 5 进程微服务集群（3×ledger + 2×gateway）与 6 场并发竞态压测 | `kboot-mesh` · `kboot-cli` · `kboot-orm` · `kboot-http` · `TLA+` | `make test-kpm-race` | [ledger_svc.k](../../tests/kpm_cluster/ledger_svc.k.html) · [gateway_svc.k](../../tests/kpm_cluster/gateway_svc.k.html) · [kboot.dev.kcl](../../tests/kpm_cluster/kboot.dev.kcl.html) |

## 一键运行全部 4 个独立示例项目测试

```bash
make test-examples
```

## 项目详解

### 1. Orders API（`examples/orders_api/`）

最经典的入门参考服务（170 行 `main.k` + 完整内存集成测试 `tests/test_orders_api.k`）：
- 一行 `import kboot.prelude;` 启用 `@Aggregate`、`@Table`、`@Get`、`@Post`、`@RequireRole`、`@Throttle`、`@OpenApi`、`@Job`。
- `POST /v1/orders` 在同一 `db.transaction()` 内原子写入订单并调用 `kboot_queue::enqueue_unique` 入队收据任务。
- 集成测试完整验证：`401` 无令牌、`403` 权限不足、`422` 字段校验汇总、`201` 事务入库 + 入队、`200/404` 查询分页以及 `run_worker_once` 执行 `@Job`。

### 2. Realtime Taskboard（`examples/taskboard_realtime/`）

演示如何在一个进程内把 DDD 事件驱动与实时协同、Inertia v2 无缝打通：
- 通过 `EventCollector` + `UnitOfWork` + `flush_uow_outbox` 在事务内落箱，并在提交后触发 `@EventListener("task.created")`。
- 监听器实时向 `WsHub` 房间广播 RFC 6455 文本帧并向 `WakeHub` 发布轻量 UI 唤醒事件。
- 搭配 `PresenceRegistry` 在线成员管理、`@Sensitive` 自动脱敏以及 `InertiaPage` 局部重载。

### 3. Payout Saga（`examples/payout_saga/`）

面向金融与高可靠异步场景的样板工程：
- `@WorkflowDef` + 记忆化 `wf_step` 防止进程重启重放导致二次打款。
- `wf_wait_signal_checked` + `wf_deliver_signal` 原子信号交接（零丢唤醒），拒绝时通过 `wf_mark_compensated` 执行幂等逆序 Saga 补偿。
- 整合 `CircuitBreaker` 熔断器、`idempotency_begin_fenced` 幂等围栏与 `mesh_inbox_accept` Webhook 收件箱去重。

### 4. SaaS Admin Console（`examples/saas_console/`）

面向生产控制面与安全治理的综合实战项目：
- `ConfigReport` 启动期一次性审计全部缺失必填环境变量；`redact_secrets` 自动遮蔽 8 类凭据；`Metrics` + `LatencyHistogram` 导出 Prometheus 文本。
- `JwtKeyRing` 实现 `k1` / `k2` 零停机密钥轮换与精确吊销；`password_hash` (PBKDF2-SHA256)、`api_key_generate` (只存 SHA-256 哈希)、`oauth_verify_pkce_exchange` 与 `Principal`/`ResourceAcl` RBAC 授权。
- 三态 `kboot_validation::Patch<T>`（`Missing` / `Null` / `Present { value }`）、`@PublicUrl` SSRF 防护、`run_migration_checked` 校验和防篡改、`db_cas_version` 乐观锁、`cache_put`/`with_lock` 分布式锁，以及 Inertia v2 初始 HTML 水合 / 局部重载 / 409 版本刷新。

### 5. 5 进程 `kpm` 微服务集群（`tests/kpm_cluster/`）

使用 `kboot.dev.kcl` 声明 3 副本 `ledger` + 2 副本 `gateway` 真实操作系统进程，支持一键 `kboot dev` 本地热重载，并在 `make test-kpm-race` 中现场通过 6 场并发竞态风暴压测（含强杀进程故障转移、并发幂等重放、熔断半开恢复等）。
