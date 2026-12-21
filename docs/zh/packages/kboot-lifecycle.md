# `kboot`：启动生命周期、内置运维探针、后台维护 Tick 与优雅停机

> **源码位置**：`packages/kboot/kboot.k`（L155–L536）  
> **核心职责**：编排从数据库初始化、多线程 Reactor 启动、内置运维端点响应、周期性后台维护 Tick 到优雅停机的全生命周期状态机。

## 1. 应用全生命周期 5 阶段

```
[1. 配置与校验]   Config.load_dotenv_file -> ConfigReport.require -> AppSettings.apply_config
       |
[2. 存储初始化]   db_open_url -> kboot::bootstrap_app(db) (框架表 + auto_migrate_models)
       |
[3. 监听与线程池] serve_app -> serve_forever -> 按 app.workers 拉起多 Reactor 工作线程
       |
[4. 事件循环]     serve_reactor_loop:
                    - HTTP/1.1 Keep-Alive 流水线 (serve_step_pipe_ex + compact_partial_arena)
                    - 内置探针短路 (handle_builtin_endpoints)
                    - 业务路由守卫 (dispatch_routes_guarded)
                    - 周期维护 Tick (run_app_tick -> maintenance_tick + tick_scheduled_jobs)
       |
[5. 优雅停机]     收到 SIGINT/SIGTERM -> reactor_stop_accept -> 排干在途连接 -> db_close
```

## 2. 核心生命周期 API 参考

| 函数 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `bootstrap_storage` | `bootstrap_storage(db) -> DomainError` | 一次性初始化 `_kboot_migrations`、`_kboot_outbox`、`_kboot_cache`、`_kboot_locks`、`_kboot_jobs`、`_kboot_workflows`、`_kboot_services` 等全部框架表 |
| `bootstrap_app` | `bootstrap_app(db) -> DomainError` | `bootstrap_storage(db)` + `kboot_orm::auto_migrate_models(db)`（自动创建所有 `kboot_models::*` 业务表与索引） |
| `handle_health` | `handle_health(app, resp)` | 输出 `200 OK` JSON，包含 `status: "ok"`、`service` 与 `version`（纯内存零 I/O，用于 K8s Liveness Probe） |
| `handle_ready` | `handle_ready(db, resp)` | 对数据库执行实时探活查询，成功返回 `200 {"status":"ready","database":"ok"}`，失败返回 `503`（用于 Readiness Probe） |
| `handle_builtin_endpoints` | `handle_builtin_endpoints(app, db, metrics, req, resp) -> bool` | 统一拦截 `/healthz`、`/readyz`、`/metrics`、`/openapi.json`、`/routes`，命中返回 `true` |
| `handle_app_request` | `handle_app_request<Ctx, CheckAuth>(app, db, ctx, rl, metrics, req, resp) { ... }` | 单请求完整处理管线（内置端点 -> 业务路由 -> 404）；最适合编写零端口占用的毫秒级集成测试 |
| `maintenance_tick` | `maintenance_tick(db, queue, now_ms) -> i64` | 清理过期 TTL 缓存 + 回收过期队列租约 + 回收过期 Outbox 租约 + 唤醒到期休眠工作流，返回总处理条数 |
| `run_app_tick` | `run_app_tick<Ctx>(db, ctx, now_ms)` | 执行 `maintenance_tick` + `kboot_queue::tick_scheduled_jobs` |
| `serve_reactor_loop` | `serve_reactor_loop<OnStep>(app, reactor, tick_interval_ms)` | 单工作线程 512-Peer 非阻塞 Reactor 主循环（含半包粘包紧凑缓冲 `compact_partial_arena`） |
| `run_startup_hooks` / `run_shutdown_hooks` | `run_startup_hooks<Ctx>(ctx) -> bool` | 编译期展开执行 `namespace kboot_lifecycle` 中的 `@OnStart`/`@OnStartSync`（打开监听前快速失败校验）与 `@OnShutdown`/`@OnShutdownSync`（严格等待 `activeConns == 0` 排空后执行，经 `GracefulLifecycle.tla` 形式化验证） |
| `serve_app` | `serve_app<Ctx, CheckAuth>(app, db, ctx, rl, metrics, tick_interval_ms) -> i32` | 生产推荐总入口：按序执行 `@OnStart`、启动 Reactor 与维护 Tick、优雅排空在途连接并在最后执行 `@OnShutdown` |

## 3. 内置运维端点清单（零代码自动挂载）

只要通过 `kboot::serve_app` 或 `kboot::handle_app_request` 分发请求，以下 5 个端点即刻可用：

| 端点 | 方法 | 响应类型 | 用途 |
| :--- | :--- | :--- | :--- |
| `/healthz` | `GET` | `application/json` | 存活探针（Liveness），不访问数据库，避免 DB 抖动导致容器被误杀重启 |
| `/readyz` | `GET` | `application/json` | 就绪探针（Readiness），校验 SQLite/PG 连接可用，异常时返回 `503` 摘除流量 |
| `/metrics` | `GET` | `text/plain` | Prometheus Exposition 文本，导出所有 `Metrics` 计数器、仪表盘与路由延迟 |
| `/openapi.json` | `GET` | `application/json` | 编译期由 `@Get`/`@Post`/`@OpenApi` 静态生成的 OpenAPI 3.1.0 规范 |
| `/routes` | `GET` | `application/json` | 已注册路由清单（方法、路径、处理器名、鉴权与限流策略） |

## 4. `tick_interval_ms` 后台维护机制与调优

`serve_app(app, db, ctx, rl, metrics, tick_interval_ms)` 的最后一个参数控制后台周期维护频率：
- **推荐生产值**：`5000`–`10000` ms（每 5–10 秒唤醒一次）。
- **单次 Tick 自动完成 4 件清理**：
  1. `kboot_orm::cache_prune_expired(db, now_ms)` 清理过期缓存键；
  2. `kboot_orm::outbox_reclaim_expired(db, now_ms)` 回收崩溃节点遗留的 Outbox 租约；
  3. `kboot_queue::reclaim_expired_leases(db, "default", now_ms)` 回收超时任务租约；
  4. `kboot_workflow::wf_wake_due_sleepers(db, now_ms)` + `kboot_queue::tick_scheduled_jobs(db, ctx, now_ms)` 唤醒休眠工作流与触发 `@Scheduled` Cron。

## 5. 零端口内存集成测试模式

```k
using var db = kboot_orm::db_open_using(":memory:");
assert(db.handle != 0 && kboot::bootstrap_app(db).is_ok());

var app = kboot::configure("TestSvc", "1.0.0");
var ctx = AppCtx { db: db };
var rl = RateLimiter { .. };
var metrics = Metrics { .. };

var req = Request { method: "GET", path: "/readyz", .. };
var resp = Response { .. };
kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role =>
    let _ = c; let _ = r; let _ = s; let _ = role; true
}
assert(resp.status == 200 && find(resp.body, "\"database\":\"ok\"") >= 0);

// 也可在测试中显式推进虚拟时间并调用维护 Tick
let cleaned = kboot::maintenance_tick(db, "default", kboot_ddd::now_ms() + 60000);
assert(cleaned >= 0);
```

- 上一篇：[kboot · 总装配与 5 大命名空间](kboot.html)
- 下一篇：[kboot · 生产部署、多线程与排障](kboot-production.html)
