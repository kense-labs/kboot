# `kboot`: Lifecycle, Built-In Probes, Maintenance Ticks & Graceful Shutdown

> **Source**: `packages/kboot/kboot.k` (L155–L536)  
> **Role**: Coordinates storage bootstrap, built-in ops endpoints (`/healthz`, `/readyz`, `/metrics`, `/openapi.json`, `/routes`), multi-worker reactor loops, periodic maintenance ticks, and graceful drain.

## 1. Lifecycle API Reference

| Function | Signature | Behavior |
| :--- | :--- | :--- |
| `bootstrap_storage` | `bootstrap_storage(db) -> DomainError` | Creates all internal framework tables (migrations, outbox, cache, locks, jobs, workflows, mesh) |
| `bootstrap_app` | `bootstrap_app(db) -> DomainError` | Runs `bootstrap_storage(db)` + `kboot_orm::auto_migrate_models(db)` |
| `handle_health` | `handle_health(app, resp)` | Zero-I/O `200 OK` liveness response (`status`, `service`, `version`) |
| `handle_ready` | `handle_ready(db, resp)` | Executes live DB probe; returns `200` or `503` readiness response |
| `handle_builtin_endpoints` | `handle_builtin_endpoints(app, db, metrics, req, resp) -> bool` | Short-circuits `/healthz`, `/readyz`, `/metrics`, `/openapi.json`, `/routes` |
| `handle_app_request` | `handle_app_request<Ctx, CheckAuth>(app, db, ctx, rl, metrics, req, resp) { ... }` | Single-request full pipeline — ideal for socket-free `k test` integration tests |
| `maintenance_tick` | `maintenance_tick(db, queue, now_ms) -> i64` | Prunes expired cache, reclaims expired queue & outbox leases, wakes due sleeping workflows |
| `run_app_tick` | `run_app_tick<Ctx>(db, ctx, now_ms)` | Runs `maintenance_tick` + `kboot_queue::tick_scheduled_jobs` |
| `run_startup_hooks` / `run_shutdown_hooks` | `run_startup_hooks<Ctx>(ctx) -> bool` | Runs compile-time `@OnStart`/`@OnStartSync` hooks fail-fast before listener open, and `@OnShutdown`/`@OnShutdownSync` hooks strictly after active connections drain (`GracefulLifecycle.tla`) |
| `serve_app` | `serve_app<Ctx, CheckAuth>(app, db, ctx, rl, metrics, tick_interval_ms) -> i32` | Production entry point: runs `@OnStart`, spawns `app.workers` reactor threads + periodic maintenance, drains in-flight requests, then runs `@OnShutdown` |

## 2. Built-In Ops Endpoints

| Endpoint | Method | Content-Type | Purpose |
| :--- | :--- | :--- | :--- |
| `/healthz` | `GET` | `application/json` | Kubernetes Liveness probe (zero DB I/O) |
| `/readyz` | `GET` | `application/json` | Kubernetes Readiness probe (checks SQLite/PG connectivity) |
| `/metrics` | `GET` | `text/plain` | Prometheus Exposition metrics |
| `/openapi.json` | `GET` | `application/json` | Compile-time generated OpenAPI 3.1.0 spec |
| `/routes` | `GET` | `application/json` | Registered route manifest |

## 3. Zero-Socket Integration Test Pattern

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
```

- Previous: [Core & Prelude](kboot.html) · Next: [Production & Scaling](kboot-production.html)
