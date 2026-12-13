// KBoot — Umbrella Full-Stack DDD Web Framework for K (Laravel for Rust equivalent).
//
// Composes all 11 modular sub-packages behind a clean `Application` bootstrapper:
//   kboot_ddd        — Aggregates, Entities, ValueObjects, DomainEvents, Outbox, CQRS, UoW
//   kboot_config     — .env, layered config, structured redacted logging, Prometheus metrics
//   kboot_auth       — SHA-256, HMAC, PBKDF2, HS256 JWT, PKCE, DDD Policy Gate
//   kboot_validation — Compile-time @Required/@Email/@Slug/@Range/@Sensitive struct validation
//   kboot_http       — Native HTTP/1.1 Server/Client, @Get/@Post routing, CORS, SSE
//   kboot_orm        — SQLite3 WAL C FFI + PG v3 wire, QueryBuilder, Migrations, Outbox
//   kboot_realtime   — Redis RESP2 client, WakeHub SSE fan-out, RFC 6455 WebSockets
//   kboot_queue      — Durable job queues, retries/DLQ, batches, Cron scheduler
//   kboot_workflow   — Durable multi-step checkpointed workflows & Saga compensation
//   kboot_inertia    — First-class Inertia.js server protocol
//   kboot_cli        — Artisan-style scaffolding & DDD code generators

namespace kboot;

import std;
import os;
import net;
import json;
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_realtime;
import kboot_queue;
import kboot_workflow;
import kboot_inertia;
import kboot_cli;
import kboot_mesh;

struct AppSettings {
    name: u8[..63] = "KBoot App",
    version: u8[..31] = "0.7.0",
    host: u8[..63] = "0.0.0.0",
    port: i32 = 8000,
    db_path: u8[..255] = ":memory:",
    cors_origins: u8[..255] = "*",
    jwt_secret: u8[..127] = "",
    max_body_bytes: i64 = 52428800,
    keepalive_enabled: bool = true,
    keepalive_max_requests: i32 = 0,
    keepalive_timeout_ms: i32 = 5000,
    reuse_port: bool = false,
    workers: i32 = 1,
    started_at_ms: i64 = 0,
}

fn configure(name: const u8[:], version: const u8[:]) -> AppSettings {
    return AppSettings {
        name: kboot_ddd::clip(name, 63),
        version: kboot_ddd::clip(version, 31),
        started_at_ms: kboot_ddd::now_ms(),
        ..
    };
}

fn with_config(app: AppSettings&, cfg: const kboot_config::Config&) {
    var h: u8[>..] = [];
    kboot_config::config_get(cfg, "HOST", app.host[..], h);
    app.host = kboot_ddd::clip(h[..], 63);
    var port = kboot_config::config_get_int(cfg, "PORT", app.port) as! i32;
    let kpm_total = kboot_config::config_get_int(cfg, "KPM_PROCESS_TOTAL", 1);
    let kpm_num = kboot_config::config_get_int(cfg, "KPM_PROCESS_NUM", 0) as! i32;
    let same_port = kboot_config::config_get_int(cfg, "KPM_SAME_PORT", 0);
    if kpm_total > 1 && kpm_num > 0 && same_port == 0 {
        port += kpm_num;
    }
    app.port = port;

    var dbp: u8[>..] = [];
    kboot_config::config_get(cfg, "DATABASE_PATH", app.db_path[..], dbp);
    app.db_path = kboot_ddd::clip(dbp[..], 255);

    var cors: u8[>..] = [];
    kboot_config::config_get(cfg, "CORS_ORIGINS", app.cors_origins[..], cors);
    app.cors_origins = kboot_ddd::clip(cors[..], 255);

    var sec: u8[>..] = [];
    kboot_config::config_get(cfg, "JWT_SECRET", app.jwt_secret[..], sec);
    app.jwt_secret = kboot_ddd::clip(sec[..], 127);
}

fn server_config(app: const AppSettings&) -> kboot_http::ServerConfig {
    return kboot_http::ServerConfig {
        host: app.host,
        port: app.port,
        max_body_bytes: app.max_body_bytes,
        cors_origins: app.cors_origins,
        keepalive_enabled: app.keepalive_enabled,
        keepalive_max_requests: app.keepalive_max_requests,
        keepalive_timeout_ms: app.keepalive_timeout_ms,
        ..
    };
}

// Run one maintenance sweep: reclaim expired job leases, expired outbox leases,
// wake durable sleeping workflows, and prune expired cache entries.
fn maintenance_tick(db: const kboot_orm::Db&, queue: const u8[:], now_ms: i64) -> i64 {
    let q_rec, _ = kboot_queue::reclaim_expired_leases(db, queue, now_ms);
    let ob_rec, _ = kboot_orm::outbox_reclaim_expired(db, now_ms);
    let wf_woke = kboot_workflow::wf_wake_due_sleepers(db, now_ms);
    let _ = kboot_orm::cache_prune_expired(db, now_ms);
    return q_rec + ob_rec + wf_woke;
}

// Initialize all KBoot core persistence tables (migrations, DDD outbox, cache/locks, queues, workflows).
fn bootstrap_storage(db: const kboot_orm::Db&) -> kboot_ddd::DomainError {
    let e1 = kboot_orm::init_framework_tables(db);
    if kboot_ddd::is_err(e1) { return e1; }
    let e1b = kboot_orm::init_cache_and_lock_tables(db);
    if kboot_ddd::is_err(e1b) { return e1b; }
    let e2 = kboot_queue::init_queue_tables(db);
    if kboot_ddd::is_err(e2) { return e2; }
    let e3 = kboot_workflow::init_workflow_tables(db);
    if kboot_ddd::is_err(e3) { return e3; }
    return kboot_mesh::init_mesh_tables(db);
}

// Built-in /health and /ready handlers verifying live DB pool connectivity.
fn handle_health(app: const AppSettings&, resp: kboot_http::Response&) {
    var out: u8[>..] = [];
    out.append("{\"status\":\"ok\",\"app\":");
    json::format_string(out, app.name[..]);
    out.append(",\"version\":");
    json::format_string(out, app.version[..]);
    out.append(",\"framework\":\"kboot\"}");
    kboot_http::resp_json(resp, 200, out[..]);
}

fn handle_ready(db: const kboot_orm::Db&, resp: kboot_http::Response&) {
    let stmt, err = kboot_orm::db_prepare(db, "SELECT 1");
    if kboot_ddd::is_err(err) {
        kboot_http::resp_json(resp, 503, "{\"status\":\"unavailable\",\"database\":\"unavailable\"}");
        return;
    }
    let ok = kboot_orm::sqlite_step(stmt) == kboot_orm::SQLITE_ROW;
    kboot_orm::sqlite_finalize(stmt);
    if !ok {
        kboot_http::resp_json(resp, 503, "{\"status\":\"unavailable\",\"database\":\"unavailable\"}");
        return;
    }
    kboot_http::resp_json(resp, 200, "{\"status\":\"ok\",\"database\":\"ok\"}");
}

// Core reactor event loop shared by single-worker, prefork multi-process, and share-nothing multi-threaded servers.
fn serve_reactor_loop<OnStep>(app: const AppSettings&, reactor: u64, tick_interval_ms: i32) {
    let scfg = server_config(app);
    var last_tick = kboot_ddd::now_ms();
    let wait_timeout: i32 = if tick_interval_ms > 0 && tick_interval_ms < 100 { tick_interval_ms } else { 100 };
    var req = kboot_http::Request { .. };
    var resp = kboot_http::Response { .. };
    var read_buf: u8[>..] = [];
    var wire_buf: u8[>..] = [];
    var ready_fds: i64[128] = [0; 128];

    // Sparse partial-buffer slots for fragmented TCP requests that span two recv() packets
    var p_fds: i64[256] = [-1; 256];
    var p_off: i64[256] = [0; 256];
    var p_len: i64[256] = [0; 256];
    var p_arena: u8[>..] = [];
    var p_active: i32 = 0;

    while !is_cancelled() {
        let nready = kboot_http::reactor_wait_raw(reactor, wait_timeout, ready_fds, 128);
        for ri in nready {
            let fd = ready_fds[ri];
            if fd <= 0 { continue; }
            read_buf.clear();
            wire_buf.clear();

            if p_active > 0 {
                for s in 256 {
                    if p_fds[s] == fd {
                        read_buf.append(p_arena[p_off[s]..p_off[s] + p_len[s]]);
                        p_fds[s] = -1;
                        p_len[s] = 0;
                        p_active -= 1;
                        if p_active == 0 { p_arena.clear(); }
                        break;
                    }
                }
            }

            var alive = true;
            var parked = false;
            var burst: i32 = 0;
            var raw_pos: i64 = 0;
            while alive && burst < 64 {
                let st = kboot_http::serve_step_pipe(fd, scfg, read_buf, raw_pos, wire_buf, req, resp) { rq, rs =>
                    let req_now = if tick_interval_ms > 0 { kboot_ddd::now_ms() } else { 0 };
                    OnStep(false, rq, rs, req_now);
                };
                if st == 1 {
                    burst += 1;
                    if raw_pos >= read_buf.len { break; }
                } else if st == 2 {
                    parked = true;
                    break;
                } else {
                    alive = false;
                    break;
                }
            }

            if wire_buf.len > 0 {
                if kboot_http::fast_send(fd, wire_buf[..]) == 0 { alive = false; }
                wire_buf.clear();
            }

            if !alive {
                kboot_http::reactor_close_peer(reactor, fd);
            } else if (parked || raw_pos < read_buf.len) && raw_pos < read_buf.len {
                let rem_len = read_buf.len - raw_pos;
                var placed = false;
                for s in 256 {
                    if p_fds[s] < 0 {
                        p_fds[s] = fd;
                        p_off[s] = p_arena.len;
                        p_len[s] = rem_len;
                        p_arena.append(read_buf[raw_pos..]);
                        p_active += 1;
                        placed = true;
                        break;
                    }
                }
                if !placed { kboot_http::reactor_close_peer(reactor, fd); }
            }
        }

        if tick_interval_ms > 0 {
            let now = kboot_ddd::now_ms();
            if now - last_tick >= tick_interval_ms {
                last_tick = now;
                OnStep(true, req, resp, now);
            }
        }
    }
}

// Run a single share-nothing OS thread worker attached to a shared listener fd & atomic accept pool.
fn serve_worker_loop<OnStep>(app: const AppSettings&, listen_fd: i32, pool: u64, worker_id: i32,
                             tick_interval_ms: i32) -> i32 {
    let reactor = kboot_http::reactor_attach_pool_raw(listen_fd, pool, worker_id);
    if reactor == 0 { return 1; }
    defer kboot_http::reactor_close(reactor);
    serve_reactor_loop(app, reactor, tick_interval_ms) { is_tick, req, resp, now =>
        OnStep(is_tick, req, resp, now);
    };
    return 0;
}

// Run native kqueue (macOS/BSD) / epoll (Linux) HTTP/1.1 Keep-Alive reactor (TCP_NODELAY,
// optional SO_REUSEPORT multi-process scaling, O(ready) syscalls, periodic tick hook & Ctrl-C cancellation).
// Callback signature: `{ is_tick, req, resp, now => ... }`.
// Important: call a helper function inside `OnStep` rather than using `return;` directly.
fn serve_forever<OnStep>(app: const AppSettings&, tick_interval_ms: i32) -> i32 {
    install_cancel_handlers();
    var reactor: u64 = 0;
    var spawned: i32 = 0;
    if app.workers <= 1 && app.port > 0 {
        let scfg = server_config(app);
        let logger = kboot_config::Logger { component: app.name, min_level: kboot_config::LOG_INFO, json_format: false };
        var msg: u8[>..] = [];
        format(msg, "listening on http://", app.host[..], ":", app.port, " (framework=kboot, reactor=kqueue/epoll, workers=1, keepalive=", scfg.keepalive_enabled, ")");
        kboot_config::log_emit(logger, kboot_config::LOG_INFO, msg[..], "");
    }
    if app.workers > 1 {
        let lfd = kboot_http::listen_open_raw(app.host[..], app.port, if app.reuse_port { 1 } else { 0 });
        if lfd < 0 { return 1; }
        spawned = kboot_http::fork_workers(app.workers);
        if spawned < 0 { return 1; }
        reactor = kboot_http::reactor_attach_raw(lfd, 1);
    } else {
        reactor = kboot_http::reactor_open_raw(app.host[..], app.port, if app.reuse_port { 1 } else { 0 });
    }
    if reactor == 0 { return 1; }
    defer kboot_http::reactor_close(reactor);

    if (app.workers <= 1 && app.port == 0) || spawned > 0 {
        let scfg = server_config(app);
        let logger = kboot_config::Logger { component: app.name, min_level: kboot_config::LOG_INFO, json_format: false };
        let actual_port = kboot_http::reactor_local_port(reactor);
        var msg: u8[>..] = [];
        format(msg, "listening on http://", app.host[..], ":", actual_port, " (framework=kboot, reactor=kqueue/epoll, workers=", app.workers, ", keepalive=", scfg.keepalive_enabled, ")");
        kboot_config::log_emit(logger, kboot_config::LOG_INFO, msg[..], "");
    }

    serve_reactor_loop(app, reactor, tick_interval_ms) { is_tick, req, resp, now =>
        OnStep(is_tick, req, resp, now);
    };
    if spawned > 0 { kboot_http::stop_forked_workers(); }
    return 0;
}

// ---------------------------------------------------------------------------
// Declarative Application Bootstrapper & Single-Call Server (v0.4.0)
// Combines auto-migrated @Table models, /health /ready /metrics /openapi.json /_routes,
// compile-time @Get/@Post/@RequireRole/@Throttle route dispatch, and @Job/@Scheduled workers!
// ---------------------------------------------------------------------------

fn bootstrap_app(db: const kboot_orm::Db&) -> kboot_ddd::DomainError {
    let e0 = bootstrap_storage(db);
    if kboot_ddd::is_err(e0) { return e0; }
    let _, em = kboot_orm::auto_migrate_models(db);
    return em;
}

fn handle_builtin_endpoints(app: const AppSettings&, db: const kboot_orm::Db&,
                            metrics: const kboot_config::Metrics&,
                            req: kboot_http::Request&, resp: kboot_http::Response&) -> bool {
    if kboot_http::match_route("GET", "/health", req) {
        handle_health(app, resp);
        kboot_http::resp_apply_security_headers(resp);
        return true;
    }
    if kboot_http::match_route("GET", "/ready", req) {
        handle_ready(db, resp);
        kboot_http::resp_apply_security_headers(resp);
        return true;
    }
    if kboot_http::match_route("GET", "/metrics", req) {
        var prom: u8[>..] = [];
        kboot_config::metrics_render_prometheus(metrics, prom);
        kboot_http::resp_text(resp, 200, prom[..]);
        kboot_http::resp_apply_security_headers(resp);
        return true;
    }
    if kboot_http::match_route("GET", "/openapi.json", req) {
        var doc: u8[>..] = [];
        kboot_http::openapi_json(app.name[..], app.version[..], doc);
        kboot_http::resp_json(resp, 200, doc[..]);
        kboot_http::resp_apply_security_headers(resp);
        return true;
    }
    if kboot_http::match_route("GET", "/_routes", req) {
        var man: u8[>..] = [];
        kboot_http::routes_manifest_json(man);
        kboot_http::resp_json(resp, 200, man[..]);
        kboot_http::resp_apply_security_headers(resp);
        return true;
    }
    return false;
}

fn handle_app_request<Ctx, CheckAuth>(app: const AppSettings&, db: const kboot_orm::Db&, ctx: Ctx&,
                                      rl: kboot_http::RateLimiter&, metrics: kboot_config::Metrics&,
                                      req: kboot_http::Request&, resp: kboot_http::Response&) {
    if handle_builtin_endpoints(app, db, metrics, req, resp) { return; }
    let matched = kboot_http::dispatch_routes_guarded(ctx, rl, metrics, req, resp) { c, rq, rs, min_role =>
        CheckAuth(c, rq, rs, min_role)
    };
    if !matched {
        kboot_http::resp_apply_security_headers(resp);
        kboot_http::resp_error(resp, kboot_ddd::err_not_found("route", req.path[..]));
    }
}

fn run_app_tick<Ctx>(db: const kboot_orm::Db&, ctx: Ctx&, now_ms: i64) {
    let _ = maintenance_tick(db, "default", now_ms);
    let _ = kboot_queue::tick_scheduled_jobs(db, ctx, now_ms);
    let _, _ = kboot_queue::run_worker_once(db, ctx, "default", now_ms, 30000);
}

// Launch a complete declarative KBoot application in one call.
// Trailing block `CheckAuth`: `{ ctx, req, resp, min_role => bool }`.
fn serve_app<Ctx, CheckAuth>(app: const AppSettings&, db: const kboot_orm::Db&, ctx: Ctx&,
                             rl: kboot_http::RateLimiter&, metrics: kboot_config::Metrics&,
                             tick_interval_ms: i32) -> i32 {
    return serve_forever(app, tick_interval_ms) { is_tick, req, resp, now =>
        if is_tick {
            run_app_tick(db, ctx, now);
        } else {
            handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, rq, rs, r =>
                CheckAuth(c, rq, rs, r)
            };
        }
    };
}
