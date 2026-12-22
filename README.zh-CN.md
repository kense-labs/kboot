# KBoot — 纯 K 语言全栈 DDD 与微服务框架

[English](README.md) | [简体中文](README.zh-CN.md)

**KBoot**（`kense-labs/kboot`）是为 [K 编程语言](https://github.com/kense-labs/klang) 打造的企业级、**100% 纯 K 语言**全栈 Web、领域驱动设计（DDD）与微服务框架。

基于**第一性原理**构建，KBoot 深度释放 K 语言的原生 AOT 编译、编译期类型化装饰器与零 GC 内存模型，在一个高度内聚的 Monorepo 中同时交付**系统级性能与体量**、**声明式工程体验**以及**经过形式化验证的分布式一致性**。

---

## 为什么是 KBoot？第一性原理视角

现代后端架构长期受困于一个由传统技术栈强加的“**不可能三角**”：

- **高生产力运行时框架**往往依赖虚拟机、垃圾回收与运行时反射，带来高内存占用、冷启动抖动与隐式性能税。
- **底层系统开发框架**虽然足够快，却迫使团队手写大量路由、鉴权、校验、队列、事务外箱与多进程协调胶水代码。
- **并发与故障场景下的正确性**（更新丢失、僵尸锁持有者、Webhook 重复投递、工作流信号丢失）几乎无法靠普通单元测试发现，往往在生产多进程部署中静默爆发。

KBoot 从底层的四个语言与系统原语出发，一次性打破这一对立：

1. **100% 纯 K 实现——零自定义 C/C++ 胶水技术债**
   `packages/` 下所有子包均为纯 K 源码（`make pure-k-check` 强制校验 `0` 个 `.c`/`.h`/`.cpp` 文件）。密码学（16 字滑动窗口 SHA-256、预计算中态 HMAC/PBKDF2、支持零停机密钥轮换的 HS256 JWT）、128 字节位掩码 LUT 校验器、HTTP/1.1 Keep-Alive Reactor、RFC 6455 WebSocket、PostgreSQL v3 线协议以及直连 `extern "sqlite3"` 动态库绑定均**无需任何 C 编译器或第三方 C 头文件 SDK**，在 **macOS ARM64、Linux ARM64/x86_64、Windows x86_64** 上一次编写即可编译出 **< 500 KB** 的原生二进制。
2. **编译期类型化装饰器——零运行时反射开销**
   依托 K 原生的 `decorator` 声明、AOP `wrap { next() }` 拦截器以及针对 `decorated<D, ...>` 和 `fields<T>` 的 `const for` 编译期展开，路由（`@Get`/`@Post`）、数据表模型（`@Table`/`@Column`）、输入校验（`@Required`/`@Email`/`@Uuid`/`@Sensitive`）、访问控制（`@RequireAuth`/`@RequireRole`/`@Throttle`）、异步任务（`@Job`/`@Scheduled`）、持久化工作流（`@WorkflowDef`）及 OpenAPI 3.1.0 文档全部在编译期完成展开。仅需一行 `import kboot.prelude;`，即可使用无命名空间前缀的简洁装饰器语法，同时保持零运行时反射损耗。
3. **`async` 优先并发与 `using` / `dispose()` 确定性资源安全**
   全部主装饰器（`@Get`..`@Route`、`@AuthGuard`、`@RequireAuth`、`@RequireRole`、`@Throttle`、`@Middleware`、`@OpenApi`、`@Traced`、`@Job`、`@Scheduled`、`@WorkflowDef`、`@RpcEndpoint`）以及基于 `task_scope()` `scope.spawn(..., max_concurrency)` 的 `kboot::serve_app` **默认均面向 `async fn`**；同步逃生口统一以 `*Sync` 结尾（`@GetSync`、`@PostSync`、`@JobSync`、`@WorkflowDefSync`、`@TracedSync`、`RequestSync`、`ResponseSync`、`serve_app_sync`）。原生可取消 `async fn` 覆盖 HTTP/1.1、纯 K RFC 8446 TLS 1.3 + mTLS、流式 SSE / LLM、PostgreSQL v3 SCRAM-SHA-256（`PgAsyncConn`）、Redis RESP2（`AsyncRedisClient` / `AsyncLayeredCache`）、持久化任务队列、工作流信号等待以及取消安全熔断器 `CircuitBreakerHandle`。配套全栈 `using var` RAII 守卫（`Db`、`DbPool`、`PoolLease`、`TxGuard`、`StmtGuard`、`MigrationLockGuard`、`TcpSocket`、`TlsCertStore`、`JobLeaseGuard`、`WorkflowRunGuard`、`WsTunnelGuard`、`ThrottleLimiter`、`MetricsHandle`），无论正常返回、早退还是 `await` 中途取消，均严格按 LIFO 顺序释放资源。
4. **34 套 TLA+ 形式化验证 + 编译器 `checkfree fn` 零越界证明 + 真实基础设施实测**
   全部 **34** 套核心并发、编译期 `@Injectable` 依赖图解析、异步取消、HTTP/1.1 Keep-Alive 优雅排空、`@OnStart`/`@OnShutdown` 生命周期、`PgAsyncTxGuard`、TOTP MFA 防重放、`TokenBucket` 令牌守恒、有界 `@Job` Worker 池排空、Bulkhead 舱壁隔离、多算法 JWKS 轮换、异步 PG 连接池与分布式协议均通过 **TLA+ / TLC 2.19 穷举模型检验**（标准 + 大规模状态空间、源码精确行号锚点、`.frozen` 不变量摘要、死锁检测、100% 动作覆盖与缺陷突变体击杀），叠加全 12 子模块 `checkfree fn` 零越界证明，并在实时 **PostgreSQL 16（FORCE RLS + 异步 SCRAM-SHA-256）**、**Redis 8**、**KMQ**、**KFS（SigV4）**、持久 Keep-Alive/Gzip/流式 SSE/在途排空压测（`make test-soak`）与 **5 进程 `kpm` 集群**上通过全部端到端与 6 场高并发竞态风暴压测。框架内置 `kboot dev` 开发服务器，开箱支持按需热重载、多服务编排与 Round-Robin 开发代理。

---

## 30 秒速览：声明式纯 K 业务服务

引入 `import kboot.prelude;` 后，领域模型、输入校验、HTTP 路由、OpenAPI 文档、限流与幂等后台任务即可直接编译为单个无反射原生可执行文件：

```k
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_http;
import kboot_orm;
import kboot_queue;

@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("customer_email", "TEXT", false)
    customer_email: u8[..127] = "",

    @Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,

    @Column("status", "TEXT", false)
    status: u8[..31] = "created",
}

@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,
}

@Query("orders.get")
struct GetOrderQuery {
    id: u8[..63] = "",
}

// 应用层 — CQRS 写模型（独占 `using var tx` 事务与持久化边界）
@CommandHandler("orders.create")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: CreateOrderCmd) -> kboot_models::Order, DomainError {
    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: cmd.customer_email,
        amount_cents: cmd.amount_cents,
        status: "created",
    };
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let err = tx.db.insert(order);
    if !err.is_ok() { return order, err; } // `using` 自动回滚！
    var jid: u8[>..] = [];
    let _, qerr = kboot_queue::enqueue_unique(tx.db, "default", "send_receipt", "{}", order.id[..], 0, 3, "", jid);
    if !qerr.is_ok() { return order, qerr; }
    return order, kboot_orm::tx_guard_commit(tx);
}

// 应用层 — CQRS 读模型
@QueryHandler("orders.get")
async fn kboot_queries::ask(ctx: const AppCtx&, q: GetOrderQuery) -> u8[>..], DomainError {
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, q.id[..], row);
    if !err.is_ok() { return [], err; }
    if !found { return [], kboot_ddd::err_not_found("order", q.id[..]); }
    return row, kboot_ddd::ok_err();
}

// 接口层 — 薄异步 HTTP 控制器（严禁在控制器内直接操作数据库！）
@Post("/v1/orders")
@Throttle(60, 60000)
@OpenApi("Create order", "Orders")
async fn kboot_routes::create_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let order, err = await kboot_ddd::dispatch_command<kboot_models::Order>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, order);
}

@Get("/v1/orders/{id}")
@OpenApi("Get order by ID", "Orders")
async fn kboot_routes::get_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let q = GetOrderQuery { id: kboot_ddd::clip(req.param("id"), 63) };
    let row, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, q);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(200, row[..]);
}

@Job("default", 3)
async fn kboot_jobs::send_receipt(db: Db, ctx: const AppCtx&, job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db; let _ = ctx; let _ = job_id; let _ = payload;
    return true;
}

// 如需同步逃生口，统一使用 `*Sync` 后缀（`@GetSync` / `RequestSync` / `ResponseSync`）
@GetSync("/v1/fast-ping")
fn kboot_routes::fast_ping(ctx: AppCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = ctx; let _ = req;
    let _ = resp.json(200, "{\"ok\":true}");
}
```

完整可运行示例请参考 [`examples/orders_api/main.k`](examples/orders_api/main.k)。

---

## 模块化架构（12 个独立子仓库 + 总装配包）

KBoot 保持严格无环的分层依赖结构（`kboot-ddd` 与 `kboot-config` 位于最底层且零内部依赖）。每个子包均作为独立公共仓库（`kense-labs/kboot-*`）维护，并以 Git Submodule 挂载在 `packages/` 下：

| 子仓库 | 挂载路径 | 模块名 | 核心职责与能力 |
|---|---|---|---|
| [kense-labs/kboot-ddd](https://github.com/kense-labs/kboot-ddd) | `packages/kboot-ddd` | `kboot_ddd` | 零依赖 DDD 内核：`@BoundedContext`、`@Aggregate`、`@Entity`、`@ValueObject`、`@CommandHandler`、`@QueryHandler`、`@Policy`、防溢出 `Money`、`AggregateMeta` 乐观锁、`EventCollector`、`UnitOfWork`、`Specification` |
| [kense-labs/kboot-config](https://github.com/kense-labs/kboot-config) | `packages/kboot-config` | `kboot_config` | `.env` 与系统环境变量分层配置、启动期 Fail-Fast 校验（`ConfigReport`/`config_require`）、敏感字段脱敏 JSON 日志、O(1) Prometheus 指标与 8 桶延迟直方图（`LatencyHistogram`） |
| [kense-labs/kboot-auth](https://github.com/kense-labs/kboot-auth) | `packages/kboot-auth` | `kboot_auth` | 纯 K 16 字滑动窗口 SHA-256、8 槽中态缓存 HMAC 与寄存器内 PBKDF2-SHA256、128 字节 LUT Base64URL、严格 HS256 JWT（`iss`/`aud`/`leeway` 与多密钥零停机轮换）、仅存哈希的 `api_key_generate`/`api_key_verify`、PAT、CSRF、OAuth 2.1 PKCE S256、临时签名 URL、层级 RBAC |
| [kense-labs/kboot-validation](https://github.com/kense-labs/kboot-validation) | `packages/kboot-validation` | `kboot_validation` | 编译期 `@Required`、`@MinLen`、`@MaxLen`、`@Range`、`@Email`、`@Slug`、`@Uuid`、`@AlphaNum`、`@OneOf`、防 SSRF `@PublicUrl`、`@Sensitive`、`@JsonName`、`@JsonIgnore`；128 字节 ASCII 位掩码 LUT；零宏 `fields<T>` JSON 与表单编解码；三态 `Patch<T>`；RFC 422 错误包 |
| [kense-labs/kboot-http](https://github.com/kense-labs/kboot-http) | `packages/kboot-http` | `kboot_http` | 纯 K TCP HTTP/1.1 Keep-Alive Reactor（自适应轮询 + 空闲连接超时回收）与客户端；按特异性排序的 `@Get`/`@Post`/`@Put`/`@Patch`/`@Delete`/`@Route`；`@RequireAuth`/`@RequireRole`/`@Throttle`/`@CacheControl`/`@Deprecated`/`@OpenApi`；实时 OpenAPI 3.1.0；`bind_and_validate`、RFC 9110 ETag `304`、`405` + `Allow`、OWASP 安全头、结构化 JSON 访问日志、RFC 7578 Multipart、CORS、SSE、O(1) 限流器 |
| [kense-labs/kboot-orm](https://github.com/kense-labs/kboot-orm) | `packages/kboot-orm` | `kboot_orm` | 纯 K 类型化 ORM：直连 `extern "sqlite3"`（256 连接池、64 槽 LRU 预编译语句缓存、`SQLITE_BUSY` 退避重试）+ 纯 K PostgreSQL v3 线协议；`@Table`/`@Column`/`@PrimaryKey`/`@Indexed` 自动建表；`insert_model`/`find_by_id`/`paginate_model_json`；嵌套 Savepoint 事务；SQL 标识符防注入守卫；校验和防漂移迁移（`run_migration_checked`）；持久化 TTL 缓存；租约围栏分布式锁；事务外箱中继 |
| [kense-labs/kboot-realtime](https://github.com/kense-labs/kboot-realtime) | `packages/kboot-realtime` | `kboot_realtime` | 纯 K RFC 6455 WebSocket 握手（SHA-1）与 TCP 帧收发、房间广播 `WsHub`、`PresenceRegistry` 在线状态注册表、Redis RESP2 客户端、定长环形缓冲 `WakeHub` SSE 扇出 |
| [kense-labs/kboot-queue](https://github.com/kense-labs/kboot-queue) | `packages/kboot-queue` | `kboot_queue` | `@Job` 与 `@Scheduled`、单调 `lease_epoch` 围栏持久化任务队列、崩溃租约自动回收、幂等入队 `enqueue_unique`、原子父子任务链（`enqueue_chain_next`）、指数退避重试、原子任务批次、死信队列重放、5 字段 Cron 调度 |
| [kense-labs/kboot-workflow](https://github.com/kense-labs/kboot-workflow) | `packages/kboot-workflow` | `kboot_workflow` | 持久化多步检查点工作流引擎：确定性步骤记忆化（`wf_step`）、`BEGIN IMMEDIATE` 原子信号等待/投递（零丢失唤醒）、持久化休眠定时器、Saga 补偿链路保护、终态不可变保证 |
| [kense-labs/kboot-inertia](https://github.com/kense-labs/kboot-inertia) | `packages/kboot-inertia` | `kboot_inertia` | 原生 Inertia.js v2 服务端协议适配（`X-Inertia`、`409 Conflict` 版本刷新、`Partial-Data`/`Partial-Except` 局部刷新、校验错误包、安全转义 HTML SPA 外壳） |
| [kense-labs/kboot-cli](https://github.com/kense-labs/kboot-cli) | `packages/kboot-cli` | `kboot_cli` | 开发者 CLI 与内置 `kpm` 开发服务器（`dev` 增量热重载、多服务 `kboot.dev.kcl` 集群编排与内置 Round-Robin 代理；`dev:ps`/`dev:status`/`dev:logs`/`dev:restart`/`dev:stop`；`new`、`make:*` DDD 生成器、`doctor`、`version`） |
| [kense-labs/kboot-mesh](https://github.com/kense-labs/kboot-mesh) | `packages/kboot-mesh` | `kboot_mesh` | 微服务运行时与治理：`@Service`/`@RpcEndpoint`、租约围栏服务注册发现与 Round-Robin 故障转移、熔断器 `CircuitBreaker`（`Closed → Open → HalfOpen` 探针上限）、带 `X-Trace-Id`/`Idempotency-Key` 透传的 RPC 客户端、跨进程幂等键存储、HMAC-SHA256 签名 Outbox→Webhook 中继与消费收件箱 |
| **总装配包**（本仓库） | `packages/kboot` | `kboot` | 聚合全部 12 个子包，提供 `kboot::configure()`、`import kboot.prelude;`、`bootstrap_app()`、`serve_forever()`、`maintenance_tick()`、全栈 E2E 测试与性能基准套件 |

---

## 快速开始

在应用中执行 `k add --name kboot kense-labs/kboot --ref main` 和 `k lock`，一并提交清单及锁文件。通过 `import kboot;` 使用公开 API，通过 `import kboot.prelude;` 引入常用类型。根包与 `packages/kboot` 使用同一份实现。

先用 `make deps` 按已提交的锁文件填充缓存。编译和测试使用 `--offline --locked`，主动变更依赖时再运行 `make lock`。托管开发服务通过 `--debug` 开启运行时检查。开发测试从同级 KPM 仓库或 `KPM_SOURCE` 安装，竞争测试可用 `KPM_BIN` 指定程序路径。

`make verify` 需要 Z3、Java 和 TLC。脚本核对源码摘要，从真实实现提取缓存与限流表的边界条件，每个证明各检查三个反例。快照模型采用三、四个工作线程，分别检查句柄使用期、镜像有效性和最终释放。每个属性的独立反例都要完成遍历并清空队列。

```bash
# 1. 递归克隆主仓库及全部 12 个子模块
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot
make deps

# 2. 执行纯 K 门禁（校验 0 个 C/C++ 文件）、审计已锁定的依赖、运行全部 13 子包 + 4 示例 + 全平台 E2E 并构建 CLI
make all test-examples

# 3. 运行实时 PostgreSQL 16（FORCE RLS + 异步 SCRAM-SHA-256）与实时 Redis 8 + KMQ + KFS 联动 E2E
make test-pg-rls
make test-live-infra

# 4. 运行原有 34 套规约和 SnapshotRestore 的 TLA+/TLC 形式化验证（标准 + 大规模状态空间，Fail-Closed）— 或通过 KAct 本地完整 CI（`make ci-kact`）
make verify
make verify-large

# 5. 运行真实 5 进程 ./kpm 并发竞态压测与内置 kboot dev 热重载 E2E
make test-kpm-race && make test-dev-server

# 6. 构建并校验 164 页中英文文档站点（0 断链，1,832 个导出符号零漂移）
make site
```

### 内置 `kpm` 开发服务器与 DDD 代码生成器

```bash
# 运行环境体检
./build/kboot doctor

# 启动单服务 2 进程工作集群 + 内置 Round-Robin 开发代理 + 源码热重载
./build/kboot dev --dir examples/orders_api --port 8000 --workers 2 --proxy 8080

# 启动由 kboot.dev.kcl 描述的多微服务集群 + 实时聚合日志 + 负载均衡代理
./build/kboot dev --dir tests/kpm_cluster --logs --proxy 19290 --proxy-service ledger

# 查看与运维开发集群
./build/kboot dev:ps --dir tests/kpm_cluster
./build/kboot dev:status --dir tests/kpm_cluster --json
./build/kboot dev:logs --dir tests/kpm_cluster ledger --tail 50 -f
./build/kboot dev:restart --dir tests/kpm_cluster gateway
./build/kboot dev:stop --dir tests/kpm_cluster

# 初始化项目与生成 DDD 构件
./build/kboot new acme-billing
./build/kboot make:aggregate billing Invoice
./build/kboot make:controller billing Invoices
./build/kboot make:job billing charge_card
./build/kboot make:workflow payout_saga
```

---

## 编译期约定命名空间

只需 `import kboot.prelude;`，框架即通过 5 个编译期约定命名空间自动发现并装配全部业务构件，零运行时反射扫描：

| 命名空间 | 装饰器 | 编译期 / 启动期行为 |
|---|---|---|
| `kboot_models` | `@Table`、`@Column`、`@PrimaryKey`、`@Indexed`、`@Aggregate` | `kboot::bootstrap_app(db)` 自动建表与建索引；支持 `insert_model`、`find_by_id_json`、`paginate_model_json`、`delete_by_id` |
| `kboot_routes` | `@Get`..`@Route`、**`@AsyncGet`..`@AsyncRoute`**、`@RequireAuth`、`@RequireRole`、`@Throttle`、`@CacheControl`、`@Deprecated`、`@OpenApi` | 按特异性自动排序的同步与原生异步路由分发（`dispatch_async_routes` / `serve_async_loop`），自动校验 `bind_and_validate`，内置 `/openapi.json`（OpenAPI 3.1.0）、`/docs`、`/sdk.ts` 与 `/_routes` |
| `kboot_listeners` | `@EventListener("order.created")` / `@EventListener("*")` | `UnitOfWork` 提交后的编译期领域事件扇出（`uow_dispatch_listeners`） |
| `kboot_jobs` | `@Job`、**`@AsyncJob`**、`@Scheduled` | 自动发现同步与取消安全异步队列 Worker（`run_async_worker_once` + `JobLeaseGuard`）及按分钟去重的定时任务（`tick_scheduled_jobs`） |
| `kboot_workflows` | `@WorkflowDef`、**`@AsyncWorkflowDef`** | 自动发现并调度持久化工作流（`dispatch_workflow` / `dispatch_async_workflow` + `wf_wait_signal_async`） |
| **AOP 拦截器** | `@Traced("label")`、`@TracedAsync("label")` | 零开销 `wrap { next() }` / `wrap { await next() }` 链路观测切面 |

---

## 形式化验证与多进程并发竞态实测

### 1. TLA+ / TLC 2.19 形式化验证（`specs/tla/` — 34 套规约，标准 + 大规模状态空间）

每份 TLA+ 规约均与核心源码精确行号锚定（`anchors.sh`）并锁定 `.frozen` 摘要，经 TLC 2.19 穷举探索（开启死锁检测、100% 动作覆盖率、Fail-Closed `VERDICT: PASS`），并逐条注入缺陷突变体证明所有不变量均具备检出能力（完整 34 套规约矩阵见 [`docs/zh/verification.md`](docs/zh/verification.md)）：

| 规约文件 | 验证协议 | 核心安全不变量 |
|---|---|---|
| [`JobQueueLease.tla`](specs/tla/JobQueueLease.tla) & [`JobChainHandoff.tla`](specs/tla/JobChainHandoff.tla) | 队列租约认领、幂等入队与父子任务链 | 单调 `lease_epoch` 围栏、过期 ACK 拒绝、父成功后严格交接子任务 |
| [`WorkflowSignal.tla`](specs/tla/WorkflowSignal.tla) & [`WorkflowBudgetCancel.tla`](specs/tla/WorkflowBudgetCancel.tla) | 工作流信号、Saga 与 AI/Agent 预算围栏 | 零丢失唤醒、Saga 补偿保留、取消或策略撤权后零新增扣费 |
| [`OutboxRelay.tla`](specs/tla/OutboxRelay.tla) & [`OptimisticLock.tla`](specs/tla/OptimisticLock.tla) | 事务外箱中继与聚合 CAS 乐观锁 | UoW 提交/回滚原子性、多中继租约围栏、零更新丢失 |
| [`DistributedLock.tla`](specs/tla/DistributedLock.tla) & [`TenantPoolIsolation.tla`](specs/tla/TenantPoolIsolation.tla) | 分布式互斥锁与多租户 PG16 RLS `DbPool` | 严格互斥、零跨租户会话泄漏、脏连接必驱逐、过期 `lease_gen` 释放拒收 |
| [`NestedTxSavepoint.tla`](specs/tla/NestedTxSavepoint.tla)、[`MigrationLedger.tla`](specs/tla/MigrationLedger.tla) & [`UpgradeRollback.tla`](specs/tla/UpgradeRollback.tla) | Savepoint 事务传播、SHA-256 迁移与跨版本升级回退 | `rollbackOnly` 阻断提交、零 Schema 漂移、单写者迁移锁、滚动升级安全回退 |
| [`QuotaReservation.tla`](specs/tla/QuotaReservation.tla)、[`ServiceCredentialRotation.tla`](specs/tla/ServiceCredentialRotation.tla) & [`TlsCertRotation.tla`](specs/tla/TlsCertRotation.tla) | 两阶段额度账本、KVault `OPS-01` 密钥轮换与 TLS 1.3 mTLS | `used + reserved <= Limit`、旧钥到期拒收、双缓冲证书快照永不撕裂 |
| [`CircuitBreaker.tla`](specs/tla/CircuitBreaker.tla)、[`IdempotencyInbox.tla`](specs/tla/IdempotencyInbox.tla) & [`StreamConsumerOffset.tla`](specs/tla/StreamConsumerOffset.tla) | 微服务熔断器、跨进程幂等与 KMQ 流式消费位点 | `HalfOpen` 探针有界、跨进程至多一次副作用、载荷冲突 `422` / 消费停机熔断 |
| [`WsHubLifecycle.tla`](specs/tla/WsHubLifecycle.tla) & [`LayeredCacheInvalidation.tla`](specs/tla/LayeredCacheInvalidation.tla) | WebSocket 房间 Hub 与 L1+L2 纪元失效缓存 | `conn_gen` 代际围栏、失效与撤权后零陈旧读 |
| [`AsyncTaskCancelDispose.tla`](specs/tla/AsyncTaskCancelDispose.tla) & [`AsyncFanoutTimeout.tla`](specs/tla/AsyncFanoutTimeout.tla) | 异步 `await` 取消、LIFO `using` 栈展开与 `tasks::timeout` 扇出 | 终态零资源泄漏、幂等 `dispose()` 至多一次、超时取消 `HalfOpen` 探针零泄漏 |
| [`AsyncJobLeaseCancel.tla`](specs/tla/AsyncJobLeaseCancel.tla) & [`AsyncServerShutdownDrain.tla`](specs/tla/AsyncServerShutdownDrain.tla) | `@Job` `JobLeaseGuard` 取消与 `AsyncServerHandle` 优雅停机排空 | 取消任务绝不滞留 `running`、排空后零新连接接入、`activeConns == 0` 后方关闭监听 |
| [`AsyncKeepAliveDrain.tla`](specs/tla/AsyncKeepAliveDrain.tla)、[`PgTlsHandshake.tla`](specs/tla/PgTlsHandshake.tla) & [`GracefulLifecycle.tla`](specs/tla/GracefulLifecycle.tla) | HTTP/1.1 Keep-Alive 排空、PG TLS 1.3 握手与 `@OnStart`/`@OnShutdown` 生命周期 | 排空期零 `keep-alive`、`PG_SSL_REQUIRE` 零明文降级、监听晚于 `@OnStart`、`@OnShutdown` 晚于零在途连接 |
| [`PgAsyncTxGuard.tla`](specs/tla/PgAsyncTxGuard.tla) & [`TotpReplayGuard.tla`](specs/tla/TotpReplayGuard.tla) | 取消安全异步 PG 事务守卫与 RFC 6238 TOTP MFA 防重放 | 事务至多提交/回滚一次、脏回滚必驱逐池连接、同时间窗零重放、一次性恢复码不可复用 |
| [`TokenBucketLimiter.tla`](specs/tla/TokenBucketLimiter.tla)、[`AsyncWorkerPoolDrain.tla`](specs/tla/AsyncWorkerPoolDrain.tla) & [`DiGraphResolution.tla`](specs/tla/DiGraphResolution.tla) | 原子令牌桶、有界 `@Job` Worker 池排空与 `@Injectable` 依赖图解析 | `0..Capacity` 守恒、停机零新领、严格拦截 DI 循环依赖、`@Override` 替身严格优先 |

### 2. 真实 5 进程 `./kpm` 微服务并发竞态压测（`tests/kpm_cluster/`）

`make test-kpm-race` 实时编译两个微服务（`ledger-svc`、`gateway-svc`），由 `kpm` 拉起 **5 进程集群（3 × `ledger-svc` + 2 × `gateway-svc`）** 并执行 6 场并发风暴验证：

1. **CAS 乐观锁扣款风暴**：60 并发扣款跨 3 个账本 OS 进程 → 余额精确一致，`0` 更新丢失。
2. **跨进程 Idempotency-Key 风暴**：30 并发 + 重放请求跨 2 网关 → 3 账本 → 精确扣款 `1` 次、缓存响应完全一致、载荷篡改返回 `422`。
3. **租约围栏分布式锁风暴**：跨 3 进程并发进入临界区 → 围栏纪元严格单调 `1..N`，`0` 区间重叠。
4. **多进程任务队列争抢**：80 次重复入队 → 40 成功 / 40 去重，3 个竞争进程消费 → 40/40 精确一次执行。
5. **签名 Outbox 中继与 Webhook 收件箱风暴**：HMAC 篡改严格 `401`，30 倍重复签名投递仅受理 `1` 次，双中继器竞争实现精确 1-to-1 投递。
6. **实时杀进程故障转移与熔断恢复**：`kpm stop ledger-0` 后 10/10 自动故障转移；全部停止后触发 `503 circuit_open`；重启后经 `HalfOpen → Closed` 自动恢复。

---

## 纯 K 性能表现与跨平台体量

以下 16 项核心子系统微基准全部运行 **100% 纯 K 代码**（Apple Silicon ARM64，`k build -O3 --lto --cpu=native`，`make bench`）——零自定义 C/C++ 代码，零 GC 停顿：

| 子系统 | 基准项 | 纯 K 吞吐量 |
|---|---|---:|
| **密码学与认证** | `sha256_64kb`（16 字滑动窗口纯 K SHA-256） | **436.7 MB/s** |
| **密码学与认证** | `sha256_4kb`（16 字滑动窗口纯 K SHA-256） | **271.0 MB/s** |
| **密码学与认证** | `pbkdf2_5k`（寄存器内 `u32[8]` 纯 K PBKDF2-SHA256） | **3.92M iter/s** |
| **密码学与认证** | `jwt_sign_verify`（中态缓存 HMAC + 128B LUT Base64URL） | **766.6K ops/s** |
| **解析 / 路由 / JSON** | `match_route_20_table`（Prefix8 编译期路由表） | **80.13M ops/s** |
| **解析 / 路由 / JSON** | `validate_struct`（128B ASCII 位掩码 LUT + `const for`） | **32.11M ops/s** |
| **解析 / 路由 / JSON** | `match_route_param`（零分配参数路由匹配） | **31.08M ops/s** |
| **解析 / 路由 / JSON** | `struct_json_rt`（零宏 `fields<T>` 结构体↔JSON 往返） | **11.38M ops/s** |
| **解析 / 路由 / JSON** | `http_req_parse`（单遍直偏移 HTTP/1.1 解析器） | **7.43M ops/s** |
| **存储 / 队列 / 实时** | `metrics_inc_64`（开放寻址 O(1) Prometheus 指标表） | **202.02M ops/s** |
| **存储 / 队列 / 实时** | `wakehub_publish`（定长环形缓冲 SSE 扇出） | **78.74M ops/s** |
| **存储 / 队列 / 实时** | `sqlite_select_json`（`extern "sqlite3"` + 64 槽 LRU 语句缓存） | **4.08M qps** |
| **存储 / 队列 / 实时** | `cache_put_get`（持久化 SQLite WAL TTL 缓存） | **1.30M ops/s** |
| **存储 / 队列 / 实时** | `dist_lock_cycle`（租约围栏分布式锁完整周期） | **630.0K ops/s** |
| **存储 / 队列 / 实时** | `queue_enqueue_claim_ack`（持久化入队 + 租约认领 + 确认） | **210.2K ops/s** |
| **存储 / 队列 / 实时** | `json_100_rows`（100 行 SQLite 查询直接输出 JSON 数组） | **123.6K qps** |

### 跨平台原生二进制体量（100% 纯 K，无需 C 工具链）

| 目标平台 | 架构 | 构建命令 | 验证门禁 | Strip 后体积 |
|---|---|---|---|---:|
| **macOS** | ARM64 (Apple Silicon) | `k build -O3 --lto --cpu=native` | 13 子包 + 4 示例 + PG16/Redis/KMQ/KFS E2E + 34/34 TLA+ + soak + `kpm` 竞态 + KAct CI | **~240 KB** |
| **Linux** | ARM64 (Ubuntu / UTM) | `k build -O3 --lto --cpu=native` | 17/17 K 测试 + 16/16 纯 K 基准 | **~285 KB** |
| **Windows 11** | x86_64 | `k build -O3` | 16/16 纯 K 基准（动态链接 `sqlite3.dll`） | **~484 KB** |

---

## 更多文档

- **在线文档站点**：[https://kense-labs.github.io/kboot/](https://kense-labs.github.io/kboot/)（250 页中英文文档，`.github/workflows/pages.yml` 自动部署）
- [`docs/zh/interactive-labs.md`](docs/zh/interactive-labs.md) — **交互式原理实验室**（6 套《Byte by Byte》风格实时硬件与协议模拟器：64B 缓存行、Prefix8 单寄存器路由、协程 LIFO 展开、128B LUT、TLA+ 僵尸围栏与 `k verify` 三阶段证明门禁）
- [`docs/zh/index.md`](docs/zh/index.md) — 文档总览（由浅入深：快速上手 → K 标准库参考 → 9 章教材 → 原生数学形式化验证 → 13 子组件 → TLA+ 与基准 → 底层进阶）
- [`docs/zh/stdlib/core-strings-collections.md`](docs/zh/stdlib/core-strings-collections.md) — **K 标准库参考**（`std`、`dictionary`、`os`、`time`、`json`、`base64`、`regex`、`tasks`、`net`、`crypto`、`tls`、`ffi`）
- [`docs/zh/formal-verification/safety-ladder-contracts.md`](docs/zh/formal-verification/safety-ladder-contracts.md) — **原生数学形式化验证**（4 章独立专题：`k verify` / `k claims`、8 级安全阶梯、`nowrap`/`requires`/`ensures`/`struct invariant`、零可信基 Houdini、有界浮点、三阶段门禁、离线验签与 KBoot 38 个 `checkfree fn` 内核）
- [`docs/zh/kboot-via-k/index.md`](docs/zh/kboot-via-k/index.md) — **《KBoot via K》深度专栏**（进阶：5 卷 21 章编译器与硬件内核专著）
- [`README.md`](README.md) — Full English Documentation
- [`docs/zh/roadmap.md`](docs/zh/roadmap.md) — KBoot × Kense OS 架构演进与落地路线图
- [`ARCHITECTURE.md`](ARCHITECTURE.md) — DDD 分层架构、编译期保证与并发运行时模型
- [`AGENTS.md`](AGENTS.md) — 面向贡献者与 AI 编程代理的工程不变量与验证清单
- [`examples/orders_api/main.k`](examples/orders_api/main.k) · [`examples/taskboard_realtime/main.k`](examples/taskboard_realtime/main.k) · [`examples/payout_saga/main.k`](examples/payout_saga/main.k) · [`examples/saas_console/main.k`](examples/saas_console/main.k) — 可运行纯 K 示例小项目

## 许可证

MIT © Kense Labs
