# `kboot`: Core Assembly, `kboot.prelude` & 5 Convention Namespaces

> **Package**: `packages/kboot/` (`kboot.k` 536 LOC + `prelude.k` 115 LOC, 100% Pure K)  
> **Role**: Unifies all 12 functional subpackages into a zero-reflection full-stack runtime with `AppSettings` fluent configuration, bare decorators via `import kboot.prelude;`, `bootstrap_app`, and `serve_app`.

## 1. Bare Decorators & Core Types via `import kboot.prelude;`

`prelude.k` intentionally declares no namespace so K type aliases preserve full decorator identity for compile-time `decorated<...>` discovery:

| Group | Unqualified Exports |
| :--- | :--- |
| **HTTP & Governance** | `@Get` `@Post` `@Put` `@Patch` `@Delete` `@Route` `@Middleware` `@UseMiddleware` `@RequireAuth` `@RequireRole` `@Throttle` `@CacheControl` `@Deprecated` `@OpenApi` |
| **AOP Tracing** | `@Traced` `@TracedAsync` |
| **ORM & DDD** | `@Table` `@Column` `@PrimaryKey` `@Indexed` `@BoundedContext` `@Aggregate` `@Entity` `@ValueObject` `@DomainEventMeta` `@EventListener` `@CommandHandler` `@QueryHandler` `@Policy` `@Invariant` |
| **Validation & JSON** | `@Required` `@MinLen` `@MaxLen` `@Range` `@Email` `@Slug` `@Uuid` `@AlphaNum` `@OneOf` `@PublicUrl` `@Sensitive` `@JsonName` `@JsonIgnore` |
| **Async & Mesh** | `@Job` `@Scheduled` `@WorkflowDef` `@Service` `@RpcEndpoint` |
| **Core Types** | `Request` `Response` `RateLimiter` `Db` `DistributedLock` `WsHub` `PresenceRegistry` `WakeHub` `CircuitBreaker` `ServiceInstance` `DomainError` `UnitOfWork` `EventCollector` `AggregateMeta` `EntityId` `Money` `CorrelationContext` `ValidationBag` `QueryBuilder` `ClaimedJob` `WorkflowHandle` `InertiaPage` `Config` `ConfigReport` `Metrics` `Logger` `JwtKeyRing` `Principal` `ResourceAcl` `GrantEntry` |

> **Naming Note**: `Patch` in `kboot.prelude` aliases `kboot_http::Patch` (`@Patch`). Always spell the three-state update enum as `kboot_validation::Patch<T>`.

## 2. The 5 Compile-Time Convention Namespaces

| Namespace | Decorators | Consumer | Compile-Time Output |
| :--- | :--- | :--- | :--- |
| `kboot_models::*` | `@Table`, `@PrimaryKey`, `@Column`, `@Indexed` | `kboot_orm::auto_migrate_models` | `CREATE TABLE` & `CREATE INDEX` DDL |
| `kboot_routes::*` | `@Get`, `@Post`, `@RequireRole`, `@Throttle`, `@OpenApi` | `kboot_http::dispatch_routes_guarded` | Prefix8 dispatch & `/openapi.json` |
| `kboot_listeners::*` | `@EventListener("event.name")` | `uow.dispatch_listeners(ctx)` | Static post-commit event fanout |
| `kboot_jobs::*` | `@Job("queue", retries)`, `@Scheduled("cron", "name")` | `kboot_queue::run_worker_once`, `tick_scheduled_jobs` | Persistent worker & Cron dispatch |
| `kboot_workflows::*` | `@WorkflowDef("name", version)` | `kboot_workflow::dispatch_workflow` | Deterministic crash-replay workflows |

## 3. `AppSettings` Fluent Builder Reference

| API | Signature | Default / Behavior |
| :--- | :--- | :--- |
| `kboot::configure` | `configure(name, version) -> AppSettings` | Initialize service name & version |
| `app.with_host` / `with_port` | `with_port(app, port) -> AppSettings&` | Bind address (`127.0.0.1:8000`) |
| `app.with_db` | `with_db(app, db_path) -> AppSettings&` | SQLite path, `:memory:`, or `postgres://...` |
| `app.with_cors` / `with_jwt_secret` | `with_cors(app, origins) -> AppSettings&` | CORS allowlist & default HS256 secret |
| `app.with_workers` | `with_workers(app, workers) -> AppSettings&` | Multi-threaded reactor worker count |
| `app.with_keepalive` | `with_keepalive(app, enabled, timeout_ms, max_reqs) -> AppSettings&` | HTTP/1.1 Keep-Alive limits |
| `app.with_trust_proxy` | `with_trust_proxy(app, trust) -> AppSettings&` | Trust `X-Forwarded-For` behind reverse proxy |
| `app.apply_config` | `apply_config(app, cfg) -> AppSettings&` | Overlay `HOST`, `PORT`, `DB_PATH`, `JWT_SECRET`, `CORS_ORIGINS` |

## 4. Minimal Full-Stack Bootstrap

```k
var cfg = Config { .. };
let _ = cfg.load_dotenv_file(".env", false);
var app = kboot::configure("ItemsAPI", "1.0.0");
let _ = app.with_db("items.db").with_workers(4).apply_config(cfg);

using var db = kboot_orm::db_open_using(app.db_path[..]);
if db.handle == 0 || !kboot::bootstrap_app(db).is_ok() { exit(1); }

var ctx = AppCtx { db: db };
var rl = RateLimiter { .. };
var metrics = Metrics { .. };
exit(kboot::serve_app(app, db, ctx, rl, metrics, 5000) { c, req, resp, role =>
    check_auth(c, req, resp, role)
});
```

- Next: [Lifecycle, Probes & Shutdown](kboot-lifecycle.html) · [Production & Scaling](kboot-production.html)
- Textbook: [Chapter 1 · Mental Model](../tutorial/ch01-mental-model.html)
