# 架构设计与第一性原理 DDD

KBoot 围绕**四项不可妥协的工程不变量**从零构建，在一个高内聚的纯 K Monorepo 中同时交付系统级原生性能、声明式开发体验以及经形式化验证的分布式一致性。

![KBoot 13 包无环分层架构](../diagrams/svg/zh/kboot-layered-architecture.svg)

## 1. 四项核心架构不变量

1. **全包 100% 纯 K（`make pure-k-check` 强制守门）**
   `packages/` 目录下严格禁止出现任何 `.c`、`.h` 或 `.cpp` 文件。密码学（`kboot-auth`）、HTTP/1.1 Keep-Alive Reactor（`kboot-http`）、RFC 6455 WebSocket（`kboot-realtime`）、PostgreSQL v3 线协议以及直连 `extern "sqlite3"`（`kboot-orm`）均为纯 K 实现，在 macOS ARM64（~240 KB）、Linux ARM64（~285 KB）与 Windows x86_64（~484 KB）上无需 C 包装 SDK 即可一致编译。
2. **严格无环分层依赖图**
   `kboot-ddd` 与 `kboot-config` 位于最底层且零内部依赖；更高层级模块严格单向向上组合进 `kboot` 总装配包，全部 12 个子包均作为独立公开 Git 仓库（`kense-labs/kboot-*`）维护。
3. **编译期特化取代运行时反射**
   路由表、建表 DDL、字段校验、JSON/表单编解码、敏感字段脱敏、领域事件监听、异步任务、持久化工作流与 OpenAPI 3.1.0 文档全部经由 K 原生 `decorator` 与 `const for`（遍历 `decorated<D, ...>` 和 `fields<T>`）在编译期完成静态展开。
4. **Fail-Closed 并发正确性验证**
   全部 9 套有状态分布式并发协议（任务租约、任务链交接、工作流信号与 Saga、事务外箱中继、CAS 乐观锁、分布式互斥锁、熔断器、幂等收件箱、WebSocket Hub 生命周期）均锚定到 `specs/tla/` 下的可执行 TLA+/TLC 规约，并在 `tests/kpm_cluster/` 5 进程真实集群下接受竞态风暴验证。

## 2. 战略四层 DDD 分层规范

每个生产级 KBoot 应用均按清晰的四层架构组织：

| 分层 | 典型目录 | 核心职责 | 涉及子包 |
|---|---|---|---|
| **领域层（Domain）** | `domain/<bounded_context>/` | 纯业务不变式、`@BoundedContext`、`@Aggregate`、`@Entity`、`@ValueObject`、防溢出 `Money`、`Specification`、`@Policy`、`DomainError`。严禁依赖 HTTP 或 SQL。 | `kboot-ddd` |
| **应用层（Application）** | `application/` | 用例编排（`@CommandHandler`、`@QueryHandler`）、`UnitOfWork` 事务边界、`EventCollector` → Outbox 暂存、持久化工作流与幂等异步任务。 | `kboot-ddd`、`kboot-queue`、`kboot-workflow` |
| **基础设施层（Infrastructure）** | `infrastructure/` | 持久化适配（`extern "sqlite3"` WAL 连接池 + 64 槽 LRU、PG v3）、实时推送（`WsHub`/`WakeHub`/Redis RESP2）、密码学与身份、服务注册发现与 RPC。 | `kboot-orm`、`kboot-realtime`、`kboot-auth`、`kboot-mesh`、`kboot-config` |
| **接口层（Interfaces）** | `interfaces/` | 传输适配器：REST/RPC 控制器（`@Get`/`@Post`）、编译期输入校验（`bind_and_validate`）、Inertia.js v2 SPA 页面、WebSocket/SSE 端点与 CLI 命令。 | `kboot-http`、`kboot-validation`、`kboot-inertia`、`kboot-cli` |

## 3. 编译期约定命名空间

![KBoot 编译期约定命名空间](../diagrams/svg/zh/compile-time-namespaces.svg)

只需引入 `import kboot.prelude;`，即可在 **5 大约定命名空间** 与 **AOP 切面** 上直接使用简洁的无前缀装饰器：

| 命名空间 | 装饰器 | 编译期 / 启动期展开效果 |
|---|---|---|
| `kboot_models` | `@Table`、`@Column`、`@PrimaryKey`、`@Indexed`、`@Aggregate` | `bootstrap_app(db)` 自动生成 `CREATE TABLE` 与 `CREATE INDEX`；支持类型化 `insert_model`、`find_by_id`、`update_model`、`paginate_model_json`、`delete_by_id` |
| `kboot_routes` | `@Get`、`@Post`、`@Put`、`@Patch`、`@Delete`、`@Route`、`@UseMiddleware`、`@RequireAuth`、`@RequireRole`、`@Throttle`、`@CacheControl`、`@Deprecated`、`@OpenApi`（含 `*Sync`） | 3 遍特异性排序分发（静态路由 > `{param}` > 通配），自动生成 `405` + `Allow`、实时 `/openapi.json`（OpenAPI 3.1.0）与 `/_routes`；薄控制器仅校验并派发 CQRS，严禁直连 DB |
| `kboot_commands` | `@Command`、`@CommandHandler`、`@CommandHandlerSync` | 编译期 CQRS 写总线（`await kboot_ddd::dispatch_command<Out>(ctx, cmd)`），独占 `using var tx` 事务、CAS 乐观锁与 `UnitOfWork` Outbox 落库 |
| `kboot_queries` | `@Query`、`@QueryHandler`、`@QueryHandlerSync` | 编译期 CQRS 读总线（`await kboot_ddd::dispatch_query<Out>(ctx, q)`），承载读模型投影、分页与旁路缓存查询 |
| `kboot_middleware` | `@AuthGuard`、`@Middleware("name")`、`@MiddlewareSync("name")` | 异步优先认证守卫与通过 `@UseMiddleware("name")` 声明式挂载的命名请求拦截器 |
| `kboot_listeners` | `@EventListener("order.created")`、`@EventListener("*")`、`@EventListenerSync` | `UnitOfWork` 提交后的编译期异步/同步领域事件扇出（`uow_dispatch_listeners`） |
| `kboot_jobs` | `@Job(queue, retries)`、`@Scheduled(cron, name)` | 自动发现租约队列 Worker（`run_worker_once`）与按分钟去重的 5 字段 Cron 定时任务（`tick_scheduled_jobs`） |
| `kboot_workflows` | `@WorkflowDef(name, version)` | 自动发现并调度持久化检查点工作流（`dispatch_workflow`） |
| **AOP 切面** | `@Traced("label")`、`@TracedSync("label")` | 零开销 `wrap { next() }` / `wrap { await next() }` 链路追踪包装 |

## 4. 编写 KBoot 服务的 K 语言内存与值工程要点

为了让业务代码同时在 TCC JIT（`k test`）与 Clang AOT（`k build`）下保持零警告、零泄漏和跨平台一致：

- **顶层所有权容器（`root struct`）**：持有内部变长数组的框架注册表与 Hub（如 `WsHub`、`PresenceRegistry`、`WakeHub`、`RateLimiter`、`Metrics`、`Config`、`UnitOfWork`）均为 `root struct`。在 K 中，`root struct` 必须由局部变量或模块级全局变量直接拥有，**不可嵌套作为另一个 struct 的字段**。
- **扁平定长值结构体**：领域模型与 DTO 使用 `u8[..63]`、`u8[..127]`、`i64`、`bool` 等内联定长字段，直接按值传递、零堆碎片。
- **尾随闭包表达式返回值**：在 `db.transaction() { ... }` 或 `wf_step(...) { out => ... }` 等尾随块内，应将最终结果作为块尾表达式返回，切勿在块内写 `return`（K 中尾随块内的 `return` 会直接从外层函数返回）。
- **编译期零越界 `checkfree fn` 与零开销调用点日志**：全部 12 个子模块的关键安全与热路径内核（`ct_eq`、128B ASCII LUT 校验、`is_safe_sql_ident`、`is_safe_inertia_location`、`path_specificity`、`ws_is_valid_utf8`、`cron_parse_nonneg`、`cb_allow_token`、`hist_observe_us`、`clip`）均通过 `checkfree fn` + `guard ... else` 在编译期消除全部运行时越界检查；`kboot-config` 日志原生采用 `src_file()` / `src_line()` 自动携带调用文件名与行号；`kboot audit` 自动守门纯 K、零 `vendor/`、四层 DDD 与 CQRS 薄控制器边界。
- **跨平台网络原语**：统一使用 `std::net`（`net::listen_tcp`、`net::accept`、`net::read`、`net::write_all`、`net::close`），避免裸 POSIX 文件描述符操作。

另可参阅仓库根目录的 [`ARCHITECTURE.md`](../../ARCHITECTURE.md) 与贡献者守则 [`AGENTS.md`](../../AGENTS.md)。
