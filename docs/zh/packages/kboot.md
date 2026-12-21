# `kboot`：总装配、`kboot.prelude` 与 5 大约定命名空间

> **所属子包**：`packages/kboot/`（`kboot.k` 536 行 + `prelude.k` 115 行，100% Pure K）  
> **核心职责**：将全部 12 个功能子包统一编织为“零反射、一键启动”的全栈应用内核，提供 `AppSettings` 链式配置、`kboot.prelude` 裸装饰器入口、`bootstrap_app` 自动建表与 `serve_app` 一行启动。

## 1. 一行 `import kboot.prelude;` 解锁全部裸装饰器与核心类型

`packages/kboot/prelude.k` 刻意不声明外层 `namespace`，将所有高频装饰器与核心类型作为原生 K 类型别名导出（K 编译器保留完整装饰器身份，所有 `decorated<...>` 编译期引擎无缝识别）：

| 类别 | 裸导出符号（无需模块前缀） |
| :--- | :--- |
| **HTTP 路由与治理** | `@Get` `@Post` `@Put` `@Patch` `@Delete` `@Route` `@Middleware` `@UseMiddleware` `@RequireAuth` `@RequireRole` `@Throttle` `@CacheControl` `@Deprecated` `@OpenApi` |
| **AOP 追踪与强类型配置** | `@Traced` `@TracedSync` `@ConfigProps` `@ConfigKey` `@ConfigRequired` |
| **ORM 建模** | `@Table` `@Column` `@PrimaryKey` `@Indexed` |
| **DDD 与 CQRS 建模** | `@BoundedContext` `@Aggregate` `@Entity` `@ValueObject` `@DomainEventMeta` `@Command` `@Query` `@CommandHandler` `@CommandHandlerSync` `@QueryHandler` `@QueryHandlerSync` `@EventListener` `@EventListenerSync` `@Policy` `@Invariant` |
| **DTO 校验与 JSON** | `@Required` `@MinLen` `@MaxLen` `@Range` `@Email` `@Slug` `@Uuid` `@AlphaNum` `@OneOf` `@PublicUrl` `@Sensitive` `@JsonName` `@JsonIgnore` |
| **异步与网格** | `@Job` `@Scheduled` `@WorkflowDef` `@Service` `@RpcEndpoint` |
| **核心框架类型** | `Request` `Response` `RequestSync` `ResponseSync` `TestApp` `PgAsyncPool` `PgAsyncLease` `JwksKeyRing` `DistributedLockGuard` `W3cTraceContext` `RateLimiter` `Db` `DistributedLock` `WsHub` `PresenceRegistry` `WakeHub` `CircuitBreaker` `ServiceInstance` `DomainError` `UnitOfWork` `EventCollector` `AggregateMeta` `EntityId` `Money` `CorrelationContext` `ValidationBag` `QueryBuilder` `ClaimedJob` `WorkflowHandle` `InertiaPage` `Config` `ConfigReport` `Metrics` `Logger` `JwtKeyRing` `Principal` `ResourceAcl` `GrantEntry` |

> **命名注意**：`Patch` 在 prelude 中指向 `@Patch`（HTTP 路由装饰器 `kboot_http::Patch`）；使用三态局部更新枚举时请始终显式写作 `kboot_validation::Patch<T>`。

## 2. 七大编译期约定命名空间（含 CQRS 读写分离）

KBoot 无需任何手写 `router.register(...)`、`orm.register(...)` 或 DI 容器配置，编译器通过 `const for` 与静态重载在编译期发现以下约定命名空间内的全部组件：

| 约定命名空间 | 标注装饰器 | 消费入口 | 编译期行为 |
| :--- | :--- | :--- | :--- |
| `kboot_models::*` | `@Table` / `@PrimaryKey` / `@Column` / `@Indexed` | `kboot::bootstrap_app(db)` -> `kboot_orm::auto_migrate_models` | 展开 `CREATE TABLE IF NOT EXISTS` 与 `CREATE INDEX` DDL |
| `kboot_routes::*` | `@Get` / `@Post` / `@RequireRole` / `@Throttle` / `@OpenApi`（含 `*Sync`） | `kboot::handle_app_request` -> `kboot_http::dispatch_routes_guarded` | 生成两阶段特异性路由匹配与 `/openapi.json`（薄控制器严禁直连 DB） |
| `kboot_commands::*` | `@CommandHandler("domain.action")` / `@CommandHandlerSync` | `await kboot_ddd::dispatch_command<Out>(ctx, cmd)` | 编译期静态分派 CQRS 写模型处理器（独占 `using var tx` 与 Outbox） |
| `kboot_queries::*` | `@QueryHandler("domain.action")` / `@QueryHandlerSync` | `await kboot_ddd::dispatch_query<Out>(ctx, q)` | 编译期静态分派 CQRS 读模型投影与分页查询 |
| `kboot_listeners::*` | `@EventListener("event.name")` / `@EventListenerSync` | `kboot_ddd::uow_dispatch_listeners(uow, ctx)` | 按事件名静态分派给异步/同步监听器 |
| `kboot_jobs::*` | `@Job("queue", max_retries)` / `@Scheduled("cron", "name")`（含 `*Sync`） | `kboot_queue::run_worker_once` / `tick_scheduled_jobs` | 按函数叶名派发持久化任务与 Cron 定时任务 |
| `kboot_workflows::*` | `@WorkflowDef("name", version)` / `@WorkflowDefSync` | `kboot_workflow::dispatch_workflow` | 按工作流名定位重放函数，支持崩溃后确定性恢复 |

## 3. `AppSettings` 完整配置 API 参考

`AppSettings` 是普通值 `struct`（可安全复制与传参），所有 `with_*` 与 `apply_config` 方法均返回 `AppSettings&` 支持流畅链式构建：

| 函数 / 方法 | 签名 | 默认值 / 说明 |
| :--- | :--- | :--- |
| `kboot::configure` | `configure(name, version) -> AppSettings` | 初始化应用名、版本与默认配置 |
| `app.with_host` | `with_host(app, host) -> AppSettings&` | 绑定地址，默认 `"127.0.0.1"` |
| `app.with_port` | `with_port(app, port) -> AppSettings&` | 监听端口，默认 `8000` |
| `app.with_db` | `with_db(app, db_path) -> AppSettings&` | SQLite 路径 / `":memory:"` / `"postgres://..."` |
| `app.with_cors` | `with_cors(app, origins) -> AppSettings&` | 允许的 CORS Origin 逗号白名单或 `"*"` |
| `app.with_jwt_secret` | `with_jwt_secret(app, secret) -> AppSettings&` | 默认 HS256 密钥（多密钥轮换推荐 `JwtKeyRing`） |
| `app.with_workers` | `with_workers(app, workers) -> AppSettings&` | 多线程 Reactor 工作线程数，默认 `1` |
| `app.with_keepalive` | `with_keepalive(app, enabled, timeout_ms, max_requests) -> AppSettings&` | HTTP/1.1 Keep-Alive 开关、空闲超时与单连接上限 |
| `app.with_trust_proxy` | `with_trust_proxy(app, trust) -> AppSettings&` | 是否信任反代注入的 `X-Forwarded-For` 作为限流客户端 IP |
| `app.apply_config` | `apply_config(app, cfg) -> AppSettings&` | 从 `Config` 读取 `HOST` / `PORT` / `DB_PATH` / `JWT_SECRET` / `CORS_ORIGINS` 等覆盖项 |
| `kboot::server_config` | `server_config(app) -> kboot_http::ServerConfig` | 导出底层 HTTP Reactor 所需配置 |

## 4. 完整最小全栈装配示例

```k
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_http;
import kboot_orm;

@Table("items")
struct kboot_models::Item {
    @PrimaryKey @Column("id", "TEXT", false) id: u8[..63] = "",
    @Column("name", "TEXT", false) name: u8[..127] = "",
}

struct AppCtx { db: Db }

@Query("items.list")
struct ListItemsQuery { page: i64 = 1 }

@QueryHandler("items.list")
async fn kboot_queries::ask(ctx: const AppCtx&, q: ListItemsQuery) -> u8[>..], DomainError {
    var out: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Item>(ctx.db, "id", false, q.page, 20, out);
    return out, err;
}

@Get("/v1/items")
@OpenApi("List items", "Items")
async fn kboot_routes::list_items(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let q = ListItemsQuery { page: req.query_int("page", 1) };
    let body, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, q);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(200, body[..]);
}

fn main() {
    var cfg = Config { .. };
    let _ = cfg.load_dotenv_file(".env", false);
    var app = kboot::configure("ItemsAPI", "1.0.0");
    let _ = app.with_db("items.db").with_workers(4).with_keepalive(true, 15000, 1000).apply_config(cfg);

    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 || !kboot::bootstrap_app(db).is_ok() { exit(1); }

    var ctx = AppCtx { db: db };
    var rl = RateLimiter { .. };
    var metrics = Metrics { .. };
    exit(kboot::serve_app(app, db, ctx, rl, metrics, 5000) { c, req, resp, role =>
        let _ = c; let _ = req; let _ = resp; let _ = role; true
    });
}
```

## 4.1 零样板内存异步/CQRS 测试夹具（`TestApp`）

`using var t = kboot::test_app_open(...)` 自动打开隔离 `:memory:` 数据库、执行 `bootstrap_app`、挂载无锁限流器与指标句柄，并在作用域结束时自动释放；直接支持 `t.with_bearer(...)`、`t.with_traceparent(...)`、`await t.get(...)` / `await t.post_json(...)`：

```k
using var t = kboot::test_app_open("OrdersAPI", "1.0.0");
assert(t.ready);
let ctx = AppCtx { db: t.db };
t.with_bearer(token[..]).with_traceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
using var resp = Response { .. };
await t.post_json(ctx, "/v1/orders", "{\"customerEmail\":\"a@b.com\",\"amountCents\":1500}", resp);
assert(resp.status == 201);
```

## 4.2 声明式 Actuator 就绪探针（`@HealthCheck`）与异步 HTTP/1.1 Keep-Alive

在 `namespace kboot_health` 中声明 `@HealthCheck("upstream") async fn ...`（同步用 `@HealthCheckSync`），`GET /ready` 将在编译期自动发现并聚合所有探针结果（全通过返回 `200`，任一失败返回 `503`）。同时，`serve_app` / `serve_peer_task` 默认支持单连接高达 100 次 HTTP/1.1 Keep-Alive 复用并在优雅停机时自动下发 `Connection: close`（经 `AsyncKeepAliveDrain.tla` 验证）。

## 5. 常见陷阱与排障

- **`root struct` 禁止放进 `AppCtx`**：`RateLimiter`、`Metrics`、`Config`、`JwtKeyRing`、`WsHub` 等均为 `root struct`，必须作为 `main()` 局部变量或模块级 `var` 声明，再按 `&` 传参。
- **`bootstrap_app` vs `bootstrap_storage`**：`bootstrap_storage(db)` 只初始化框架内部表（迁移、外箱、缓存、分布锁、队列、工作流、网格）；`bootstrap_app(db)` 在此基础上额外执行 `auto_migrate_models(db)` 自动建表所有 `kboot_models::*` 结构体。

- 下一篇：[kboot · 生命周期、探针与优雅停机](kboot-lifecycle.html) · [kboot · 生产部署与多线程排障](kboot-production.html)
- 教材配套：[第 1 章 · 心智模型与 5 大命名空间](../tutorial/ch01-mental-model.html)
