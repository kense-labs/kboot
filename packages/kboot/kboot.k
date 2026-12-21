// KBoot — 100% Pure-K Enterprise DDD Full-Stack Web Framework.
//
// Composes all 11 modular sub-packages behind a clean `Application` bootstrapper:
//   kboot_ddd        — Aggregates, Entities, ValueObjects, DomainEvents, Outbox, CQRS, UoW
//   kboot_config     — .env, layered config, structured redacted logging, Prometheus metrics
//   kboot_auth       — SHA-256, HMAC, PBKDF2, HS256 JWT, PKCE, DDD Policy Gate
//   kboot_validation — Compile-time @Required/@Email/@Slug/@Range/@Sensitive struct validation
//   kboot_http       — Native HTTP/1.1 Server/Client, @Get/@Post routing, CORS, SSE
//   kboot_orm        — Pure-K SQLite3 WAL (extern sqlite3) + PG v3 wire, QueryBuilder, Migrations, Outbox
//   kboot_realtime   — Redis RESP2 client, WakeHub SSE fan-out, RFC 6455 WebSockets
//   kboot_queue      — Durable job queues, retries/DLQ, batches, Cron scheduler
//   kboot_workflow   — Durable multi-step checkpointed workflows & Saga compensation
//   kboot_inertia    — First-class Inertia.js server protocol
//   kboot_cli        — Developer CLI, kpm dev server & DDD code generators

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
    cors_origins: u8[..255] = "",
    jwt_secret: u8[..127] = "",
    max_body_bytes: i64 = 52428800,
    keepalive_enabled: bool = true,
    keepalive_max_requests: i32 = 0,
    keepalive_timeout_ms: i32 = 5000,
    gzip_enabled: bool = true,
    trust_proxy: bool = false,
    expose_internal_endpoints: bool = true,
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

    app.keepalive_enabled = kboot_config::config_get_bool(cfg, "KBOOT_KEEPALIVE_ENABLED", app.keepalive_enabled);
    let ka_to = kboot_config::config_get_int(cfg, "KBOOT_KEEPALIVE_TIMEOUT_MS", app.keepalive_timeout_ms);
    if ka_to > 0 && ka_to <= 300000 { app.keepalive_timeout_ms = ka_to as! i32; }
    let ka_max = kboot_config::config_get_int(cfg, "KBOOT_KEEPALIVE_MAX_REQUESTS", app.keepalive_max_requests);
    if ka_max >= 0 && ka_max <= 100000 { app.keepalive_max_requests = ka_max as! i32; }
    app.gzip_enabled = kboot_config::config_get_bool(cfg, "KBOOT_GZIP_ENABLED", app.gzip_enabled);

    app.trust_proxy = kboot_config::config_get_int(cfg, "TRUST_PROXY", if app.trust_proxy { 1 } else { 0 }) != 0;
    app.expose_internal_endpoints = kboot_config::config_get_int(cfg, "EXPOSE_INTERNAL_ENDPOINTS", if app.expose_internal_endpoints { 1 } else { 0 }) != 0;
}

fn apply_config(app: AppSettings&, cfg: const kboot_config::Config&) -> AppSettings& {
    with_config(app, cfg);
    return app;
}

fn with_host(app: AppSettings&, host: const u8[:]) -> AppSettings& {
    app.host = kboot_ddd::clip(host, 63);
    return app;
}

fn with_port(app: AppSettings&, port: i32) -> AppSettings& {
    app.port = port;
    return app;
}

fn with_db(app: AppSettings&, db_path: const u8[:]) -> AppSettings& {
    app.db_path = kboot_ddd::clip(db_path, 255);
    return app;
}

fn with_cors(app: AppSettings&, origins: const u8[:]) -> AppSettings& {
    app.cors_origins = kboot_ddd::clip(origins, 255);
    return app;
}

fn with_jwt_secret(app: AppSettings&, secret: const u8[:]) -> AppSettings& {
    app.jwt_secret = kboot_ddd::clip(secret, 127);
    return app;
}

fn with_workers(app: AppSettings&, workers: i32) -> AppSettings& {
    if workers > 0 { app.workers = workers; }
    return app;
}

fn with_keepalive(app: AppSettings&, enabled: bool, timeout_ms: i32, max_requests: i32) -> AppSettings& {
    app.keepalive_enabled = enabled;
    app.keepalive_timeout_ms = timeout_ms;
    app.keepalive_max_requests = max_requests;
    return app;
}

fn with_trust_proxy(app: AppSettings&, trust: bool) -> AppSettings& {
    app.trust_proxy = trust;
    return app;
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
        trust_proxy: app.trust_proxy,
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
    return kboot_orm::init_framework_tables(db)
        .and_then() { kboot_orm::init_cache_and_lock_tables(db) }
        .and_then() { kboot_queue::init_queue_tables(db) }
        .and_then() { kboot_workflow::init_workflow_tables(db) }
        .and_then() { kboot_mesh::init_mesh_tables(db) };
}

// Built-in /health and /ready handlers (Async-First `Response` + sync `ResponseSync`).
fn handle_health(app: const AppSettings&, resp: kboot_http::Response&) {
    var out: u8[>..] = [];
    out.append("{\"status\":\"ok\",\"app\":");
    json::format_string(out, app.name[..]);
    out.append(",\"version\":");
    json::format_string(out, app.version[..]);
    out.append(",\"framework\":\"kboot\",\"runtime\":\"async\"}");
    let _ = resp.json(200, out[..]);
}

fn handle_ready(db: const kboot_orm::Db&, resp: kboot_http::Response&) {
    using var st = kboot_orm::db_stmt_using(db, "SELECT 1");
    if st.stmt == 0 {
        let _ = resp.json(503, "{\"status\":\"unavailable\",\"database\":\"unavailable\"}");
        return;
    }
    let ok = kboot_orm::sqlite_step(st.stmt) == kboot_orm::SQLITE_ROW;
    if !ok {
        let _ = resp.json(503, "{\"status\":\"unavailable\",\"database\":\"unavailable\"}");
        return;
    }
    let _ = resp.json(200, "{\"status\":\"ok\",\"database\":\"ok\"}");
}

fn handle_health(app: const AppSettings&, resp: kboot_http::ResponseSync&) {
    var out: u8[>..] = [];
    out.append("{\"status\":\"ok\",\"app\":");
    json::format_string(out, app.name[..]);
    out.append(",\"version\":");
    json::format_string(out, app.version[..]);
    out.append(",\"framework\":\"kboot\"}");
    let _ = resp.json(200, out[..]);
}

fn handle_ready(db: const kboot_orm::Db&, resp: kboot_http::ResponseSync&) {
    using var st = kboot_orm::db_stmt_using(db, "SELECT 1");
    if st.stmt == 0 {
        let _ = resp.json(503, "{\"status\":\"unavailable\",\"database\":\"unavailable\"}");
        return;
    }
    let ok = kboot_orm::sqlite_step(st.stmt) == kboot_orm::SQLITE_ROW;
    if !ok {
        let _ = resp.json(503, "{\"status\":\"unavailable\",\"database\":\"unavailable\"}");
        return;
    }
    let _ = resp.json(200, "{\"status\":\"ok\",\"database\":\"ok\"}");
}

fn compact_partial_arena(p_fds: const i64[256]&, p_off: i64[256]&, p_len: const i64[256]&, p_arena: u8[>..]&) {
    var p_compact: u8[>..] = [];
    for s in 256 {
        if p_fds[s] > 0 && p_len[s] > 0 {
            let new_off = p_compact.len;
            p_compact.append(p_arena[p_off[s]..p_off[s] + p_len[s]]);
            p_off[s] = new_off;
        }
    }
    p_arena.clear();
    p_arena.append(p_compact[..]);
}

// Core reactor event loop shared by single-worker, prefork multi-process, and share-nothing multi-threaded servers.
fn serve_reactor_loop<OnStep>(app: const AppSettings&, reactor: u64, tick_interval_ms: i32) {
    let scfg = server_config(app);
    var drain_scfg = scfg;
    drain_scfg.keepalive_enabled = false;
    kboot_http::reactor_set_keepalive_timeout(reactor, app.keepalive_timeout_ms);
    kboot_http::reactor_set_read_timeout(reactor, scfg.read_timeout_ms);
    let p_arena_cap = if scfg.max_body_bytes + 4194304 > 16777216 { scfg.max_body_bytes + 4194304 } else { 16777216 };
    var last_tick = kboot_ddd::now_ms();
    let wait_timeout: i32 = if tick_interval_ms > 0 && tick_interval_ms < 100 { tick_interval_ms } else { 100 };
    var req = kboot_http::RequestSync { .. };
    var resp = kboot_http::ResponseSync { .. };
    var read_buf: u8[>..] = [];
    var wire_buf: u8[>..] = [];
    var ready_fds: i64[128] = [0; 128];
    var ev_fds: i64[128] = [0; 128];

    // Sparse partial-buffer slots for fragmented TCP requests and >64-request pipeline bursts
    var p_fds: i64[256] = [-1; 256];
    var p_off: i64[256] = [0; 256];
    var p_len: i64[256] = [0; 256];
    var p_more: bool[256] = [false; 256];
    var p_sent_100: bool[256] = [false; 256];
    var p_arena: u8[>..] = [];
    var p_active: i32 = 0;
    var p_live_bytes: i64 = 0;

    var draining = false;
    var drain_deadline: i64 = 0;

    loop {
        if !draining && is_cancelled() {
            draining = true;
            kboot_http::reactor_stop_accept(reactor);
            drain_deadline = kboot_ddd::now_ms() + 2000;
        }
        if draining {
            if kboot_http::reactor_active_conns(reactor) <= 0 || kboot_ddd::now_ms() >= drain_deadline {
                break;
            }
        }

        // Check if any peer has buffered pipelined requests ready without waiting on poll
        var has_more = false;
        if p_active > 0 {
            for s in 256 {
                if p_fds[s] > 0 && p_more[s] { has_more = true; break; }
            }
        }
        let poll_ms: i32 = if has_more { 0 } else if draining { 50 } else { wait_timeout };
        var nready = kboot_http::reactor_wait_raw(reactor, poll_ms, ready_fds, 128);

        // Purge partial buffers for any FDs evicted by idle keepalive timeout (prevents FD-reuse smuggling)
        loop {
            let nev = kboot_http::reactor_take_evicted(reactor, ev_fds);
            if nev <= 0 { break; }
            if p_active > 0 {
                for ei in nev {
                    let efd = ev_fds[ei];
                    for s in 256 {
                        if p_fds[s] == efd {
                            p_fds[s] = -1;
                            p_live_bytes -= p_len[s];
                            p_len[s] = 0;
                            p_more[s] = false;
                            p_sent_100[s] = false;
                            p_active -= 1;
                            break;
                        }
                    }
                }
            }
        }

        // Append any ready pipelined FDs not already in ready_fds
        if has_more && nready < 128 {
            for s in 256 {
                if p_fds[s] > 0 && p_more[s] && nready < 128 {
                    let mfd = p_fds[s];
                    var dup = false;
                    for ri in nready {
                        if ready_fds[ri] == mfd { dup = true; break; }
                    }
                    if !dup {
                        ready_fds[nready] = mfd;
                        nready += 1;
                    }
                }
            }
        }

        for ri in nready {
            let fd = ready_fds[ri];
            if fd <= 0 { continue; }
            read_buf.clear();
            wire_buf.clear();

            var sent_100 = false;
            if p_active > 0 {
                for s in 256 {
                    if p_fds[s] == fd {
                        read_buf.append(p_arena[p_off[s]..p_off[s] + p_len[s]]);
                        sent_100 = p_sent_100[s];
                        p_fds[s] = -1;
                        p_live_bytes -= p_len[s];
                        p_len[s] = 0;
                        p_more[s] = false;
                        p_sent_100[s] = false;
                        p_active -= 1;
                        if p_active == 0 {
                            p_arena.clear();
                            p_live_bytes = 0;
                        }
                        break;
                    }
                }
            }

            var alive = true;
            var parked = false;
            var streamed = false;
            var burst: i32 = 0;
            var raw_pos: i64 = 0;
            while alive && burst < 64 {
                let will_close = draining || kboot_http::reactor_peer_will_close(reactor, fd, scfg.keepalive_max_requests);
                let eff_cfg = if will_close { drain_scfg } else { scfg };
                let st = kboot_http::serve_step_pipe_ex(fd, eff_cfg, read_buf, raw_pos, wire_buf, req, resp, sent_100) { rq, rs =>
                    let req_now = if tick_interval_ms > 0 { kboot_ddd::now_ms() } else { 0 };
                    OnStep(false, rq, rs, req_now);
                };
                if st == 1 {
                    burst += 1;
                    kboot_http::reactor_mark_peer_partial(reactor, fd, 0);
                    if !kboot_http::reactor_inc_peer_reqs(reactor, fd, scfg.keepalive_max_requests) {
                        alive = false;
                        break;
                    }
                    if raw_pos >= read_buf.len { break; }
                } else if st == 2 {
                    parked = true;
                    kboot_http::reactor_mark_peer_partial(reactor, fd, 1);
                    break;
                } else if st == 3 {
                    streamed = true;
                    break;
                } else {
                    alive = false;
                    break;
                }
            }

            if wire_buf.len > 0 {
                if !streamed {
                    if kboot_http::fast_send(fd, wire_buf[..]) == 0 { alive = false; }
                }
                wire_buf.clear();
            }

            if streamed {
                kboot_http::reactor_detach_peer(reactor, fd);
            } else if !alive {
                kboot_http::reactor_close_peer(reactor, fd);
            } else if raw_pos < read_buf.len {
                let rem_len = read_buf.len - raw_pos;
                var placed = false;
                if p_live_bytes + rem_len <= p_arena_cap {
                    if p_arena.len + rem_len > p_arena_cap {
                        compact_partial_arena(p_fds, p_off, p_len, p_arena);
                    }
                    for s in 256 {
                        if p_fds[s] < 0 {
                            p_fds[s] = fd;
                            p_off[s] = p_arena.len;
                            p_len[s] = rem_len;
                            p_more[s] = !parked;
                            p_sent_100[s] = sent_100;
                            p_arena.append(read_buf[raw_pos..]);
                            p_active += 1;
                            p_live_bytes += rem_len;
                            placed = true;
                            break;
                        }
                    }
                }
                if !placed {
                    let _ = kboot_http::fast_send(fd,
                        "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: 27\r\nConnection: close\r\n\r\n{\"error\":\"buffer_overload\"}");
                    kboot_http::reactor_close_peer(reactor, fd);
                }
            }
        }

        // Compact p_arena to avoid unbounded heap growth while partial peers stay active
        if p_active == 0 {
            if p_arena.len > 0 { p_arena.clear(); }
            p_live_bytes = 0;
        } else if p_arena.len > 65536 && p_arena.len > p_live_bytes * 2 {
            compact_partial_arena(p_fds, p_off, p_len, p_arena);
        }

        if !draining && tick_interval_ms > 0 {
            let now = kboot_ddd::now_ms();
            if now - last_tick >= tick_interval_ms {
                last_tick = now;
                OnStep(true, req, resp, now);
            }
        }
    }
}

// Run a single share-nothing OS thread worker attached to a shared listener fd & atomic accept pool.
fn serve_worker_loop<OnStep>(app: const AppSettings&, listen_fd: i64, pool: u64, worker_id: i32,
                             tick_interval_ms: i32) -> i32 {
    using var r = kboot_http::reactor_guard_wrap(kboot_http::reactor_attach_pool_raw(listen_fd, pool, worker_id));
    if r.rh == 0 { return 1; }
    serve_reactor_loop(app, r.rh, tick_interval_ms) { is_tick, req, resp, now =>
        OnStep(is_tick, req, resp, now);
    };
    return 0;
}

// Run Pure-K HTTP/1.1 Keep-Alive + Pipelining reactor (periodic tick hook & Ctrl-C cancellation).
// Callback signature: `{ is_tick, req, resp, now => ... }`.
// Important: call a helper function inside `OnStep` rather than using `return;` directly.
fn serve_forever<OnStep>(app: const AppSettings&, tick_interval_ms: i32) -> i32 {
    install_cancel_handlers();
    let scfg = server_config(app);
    let logger = kboot_config::Logger { component: app.name, min_level: kboot_config::LOG_INFO, json_format: false };
    using var r = kboot_http::reactor_open_using(app.host[..], app.port, if app.reuse_port { 1 } else { 0 });
    if r.rh == 0 { return 1; }

    let actual_port = kboot_http::reactor_local_port(r.rh);
    var msg: u8[>..] = [];
    format(msg, "listening on http://", app.host[..], ":", actual_port,
           " (framework=kboot, reactor=pure-k, workers=", app.workers, ", keepalive=", scfg.keepalive_enabled, ")");
    logger.info(msg[..], "");

    serve_reactor_loop(app, r.rh, tick_interval_ms) { is_tick, req, resp, now =>
        OnStep(is_tick, req, resp, now);
    };
    return 0;
}

// ---------------------------------------------------------------------------
// Declarative Application Bootstrapper & Single-Call Server (v0.4.0)
// Combines auto-migrated @Table models, /health /ready /metrics /openapi.json /_routes,
// compile-time @Get/@Post/@RequireRole/@Throttle route dispatch, and @Job/@Scheduled workers!
// ---------------------------------------------------------------------------

fn bootstrap_app(db: const kboot_orm::Db&) -> kboot_ddd::DomainError {
    let e0 = bootstrap_storage(db);
    if !e0.is_ok() { return e0; }
    let _, em = kboot_orm::auto_migrate_models(db);
    return em;
}

fn handle_builtin_endpoints_sync(app: const AppSettings&, db: const kboot_orm::Db&,
                                 metrics: const kboot_config::Metrics&,
                                 req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) -> bool {
    if kboot_http::match_route("GET", "/health", req) {
        handle_health(app, resp);
        let _ = resp.security_headers();
        return true;
    }
    if kboot_http::match_route("GET", "/ready", req) {
        handle_ready(db, resp);
        let _ = resp.security_headers();
        return true;
    }
    if !app.expose_internal_endpoints { return false; }
    if kboot_http::match_route("GET", "/metrics", req) {
        var prom: u8[>..] = [];
        metrics.render_prometheus(prom);
        let _ = resp.text(200, prom[..]).security_headers();
        return true;
    }
    if kboot_http::match_route("GET", "/openapi.json", req) {
        var doc: u8[>..] = [];
        kboot_http::openapi_json(app.name[..], app.version[..], doc);
        let _ = resp.json(200, doc[..]).security_headers();
        return true;
    }
    if kboot_http::match_route("GET", "/_routes", req) {
        var man: u8[>..] = [];
        kboot_http::routes_manifest_json(man);
        let _ = resp.json(200, man[..]).security_headers();
        return true;
    }
    return false;
}

fn handle_app_request_sync<Ctx, CheckAuth>(app: const AppSettings&, db: const kboot_orm::Db&, ctx: Ctx&,
                                           rl: kboot_http::RateLimiter&, metrics: kboot_config::Metrics&,
                                           req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    if handle_builtin_endpoints_sync(app, db, metrics, req, resp) { return; }
    let matched = kboot_http::dispatch_routes_guarded_sync(ctx, rl, metrics, req, resp) { c, rq, rs, min_role =>
        CheckAuth(c, rq, rs, min_role)
    };
    if !matched {
        let _ = resp.security_headers().error(kboot_ddd::err_not_found("route", req.path[..]));
    }
}

fn run_app_tick_sync<Ctx>(db: const kboot_orm::Db&, ctx: Ctx&, now_ms: i64) {
    let _ = maintenance_tick(db, "default", now_ms);
    let _ = kboot_queue::tick_scheduled_jobs_sync(db, ctx, now_ms);
    let _, _ = kboot_queue::run_worker_once_sync(db, ctx, "default", now_ms, 30000);
}

// Synchronous escape-hatch server (`@GetSync`..`@RouteSync`, `@JobSync`, `@ScheduledSync`).
fn serve_app_sync<Ctx, CheckAuth>(app: const AppSettings&, db: const kboot_orm::Db&, ctx: Ctx&,
                                  rl: kboot_http::RateLimiter&, metrics: kboot_config::Metrics&,
                                  tick_interval_ms: i32) -> i32 {
    return serve_forever(app, tick_interval_ms) { is_tick, req, resp, now =>
        if is_tick {
            run_app_tick_sync(db, ctx, now);
        } else {
            handle_app_request_sync(app, db, ctx, rl, metrics, req, resp) { c, rq, rs, r =>
                CheckAuth(c, rq, rs, r)
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Async-First Declarative Application Runtime (`@Get`..`@Route`, `@AuthGuard`, `task_scope`, `using`)
// Built-in /health, /ready, /metrics, /openapi.json, /_routes + concurrent per-connection tasks!
// ---------------------------------------------------------------------------

async fn handle_ready_with_checks<Ctx>(db: const kboot_orm::Db&, ctx: const Ctx&, resp: kboot_http::Response&) {
    var db_ok = false;
    {
        using var st = kboot_orm::db_stmt_using(db, "SELECT 1");
        if st.stmt != 0 && kboot_orm::sqlite_step(st.stmt) == kboot_orm::SQLITE_ROW {
            db_ok = true;
        }
    }
    var all_ok = db_ok;
    var checks: u8[>..] = [];
    checks.append("{\"database\":");
    checks.append(if db_ok { "\"ok\"" } else { "\"unavailable\"" });
    const for <FnName, Probe, Meta> in decorated<kboot_config::HealthCheck, namespace kboot_health> {
        let _ = FnName;
        let ok = await Probe(ctx);
        if !ok { all_ok = false; }
        checks.push(',');
        json::format_string(checks, Meta.name);
        checks.append(if ok { ":\"ok\"" } else { ":\"unavailable\"" });
    }
    const for <FnName, Probe, Meta> in decorated<kboot_config::HealthCheckSync, namespace kboot_health> {
        let _ = FnName;
        let ok = Probe(ctx);
        if !ok { all_ok = false; }
        checks.push(',');
        json::format_string(checks, Meta.name);
        checks.append(if ok { ":\"ok\"" } else { ":\"unavailable\"" });
    }
    checks.push('}');
    var body: u8[>..] = [];
    body.append("{\"status\":");
    body.append(if all_ok { "\"ok\"" } else { "\"unavailable\"" });
    body.append(",\"database\":");
    body.append(if db_ok { "\"ok\"" } else { "\"unavailable\"" });
    body.append(",\"checks\":");
    body.append(checks[..]);
    body.push('}');
    let _ = resp.json(if all_ok { 200 } else { 503 }, body[..]);
}

async fn handle_builtin_endpoints<Ctx>(app: const AppSettings&, db: kboot_orm::Db, ctx: const Ctx&,
                                       metrics: kboot_http::MetricsHandle,
                                       req: kboot_http::Request&, resp: kboot_http::Response&) -> bool {
    if kboot_http::async_match_route("GET", "/health", req) {
        handle_health(app, resp);
        kboot_http::async_resp_security_headers(resp);
        return true;
    }
    if kboot_http::async_match_route("GET", "/ready", req) {
        await handle_ready_with_checks(db, ctx, resp);
        kboot_http::async_resp_security_headers(resp);
        return true;
    }
    if !app.expose_internal_endpoints { return false; }
    if kboot_http::async_match_route("GET", "/metrics", req) {
        var prom: u8[>..] = [];
        kboot_http::metrics_handle_prometheus(metrics, prom);
        let _ = resp.text(200, prom[..]);
        kboot_http::async_resp_security_headers(resp);
        return true;
    }
    if kboot_http::async_match_route("GET", "/openapi.json", req) {
        var doc: u8[>..] = [];
        kboot_http::openapi_json(app.name[..], app.version[..], doc);
        let _ = resp.json(200, doc[..]);
        kboot_http::async_resp_security_headers(resp);
        return true;
    }
    if kboot_http::async_match_route("GET", "/_routes", req) {
        var man: u8[>..] = [];
        kboot_http::routes_manifest_json(man);
        let _ = resp.json(200, man[..]);
        kboot_http::async_resp_security_headers(resp);
        return true;
    }
    return false;
}

async fn handle_app_request<Ctx>(app: const AppSettings&, db: kboot_orm::Db, ctx: const Ctx&,
                                 rl: kboot_http::ThrottleLimiter, metrics: kboot_http::MetricsHandle,
                                 req: kboot_http::Request&, resp: kboot_http::Response&) {
    if !(await handle_builtin_endpoints(app, db, ctx, metrics, req, resp)) {
        let matched = await kboot_http::dispatch_routes_guarded(ctx, rl, metrics, req, resp);
        if !matched {
            kboot_http::async_resp_security_headers(resp);
            let _ = resp.error(kboot_ddd::err_not_found("route", req.path[..req.path_len]));
        }
    }
    if app.gzip_enabled {
        let _ = kboot_http::resp_compress_gzip(req, resp, 512, 6);
    }
}

async fn run_app_tick<Ctx>(db: kboot_orm::Db, ctx: const Ctx&, now_ms: i64) {
    let _ = maintenance_tick(db, "default", now_ms);
    let _ = await kboot_queue::tick_scheduled_jobs(db, ctx, now_ms);
    let _ = await kboot_queue::run_worker_once(db, ctx, "default", now_ms, 30000);
}

const ASYNC_MAX_KEEPALIVE_REQS: i32 = 100;

// Per-connection async task owned by `task_scope()` — reuses HTTP/1.1 Keep-Alive connections up to
// `ASYNC_MAX_KEEPALIVE_REQS`, suppresses bodies on `HEAD`, forces `Connection: close` when draining,
// and guarantees deterministic `using` cleanup on EOF, error, or mid-await cancellation.
// Formally verified by specs/tla/AsyncKeepAliveDrain.tla
async fn serve_peer_task<Ctx>(peer_lease: kboot_http::AsyncPeerLease,
                              app: AppSettings, db: kboot_orm::Db, ctx: Ctx,
                              rl: kboot_http::ThrottleLimiter, metrics: kboot_http::MetricsHandle) {
    using var peer = peer_lease;
    if !kboot_http::async_peer_valid(peer) { return; }
    let ka_timeout = if app.keepalive_timeout_ms > 0 { app.keepalive_timeout_ms } else { 5000 };
    let ka_max = if app.keepalive_max_requests > 0 { app.keepalive_max_requests } else { ASYNC_MAX_KEEPALIVE_REQS };
    var carry: u8[>..] = [];
    var reqs_on_conn: i32 = 0;
    loop {
        if kboot_http::async_server_is_draining(peer.srv) || is_cancelled() { break; }
        using var req = kboot_http::Request { .. };
        var client_ka = false;
        let rc = await kboot_http::read_request_async_ka(peer.fd, ka_timeout, carry, req, client_ka);
        if rc != 1 { break; }
        reqs_on_conn += 1;
        using var resp = kboot_http::Response { .. };
        await handle_app_request(app, db, ctx, rl, metrics, req, resp);
        let draining = kboot_http::async_server_is_draining(peer.srv) || is_cancelled();
        let keep_alive = app.keepalive_enabled && client_ka && !draining && reqs_on_conn < ka_max;
        let is_head = req.method[..req.method_len] == "HEAD";
        if !(await kboot_http::write_response_async_ka(peer.fd, resp, keep_alive, is_head, ka_timeout)) { break; }
        if !keep_alive { break; }
    }
}

// Cooperative async HTTP/1.1 accept loop (100% non-blocking — composable inside `tasks::join2` / `tasks::timeout`).
// Supports HTTP/1.1 Keep-Alive connection reuse and deterministic `using` drain on shutdown/cancel!
async fn serve_async_loop<Ctx>(srv: kboot_http::AsyncServerHandle, app: AppSettings,
                               db: kboot_orm::Db, ctx: Ctx,
                               max_requests: i64 = 0, accept_poll_ms: i32 = 100) -> i64 {
    using var rl = kboot_http::throttle_limiter_new();
    using var metrics = kboot_http::metrics_handle_new();
    let ka_timeout = if app.keepalive_timeout_ms > 0 { app.keepalive_timeout_ms } else { 5000 };
    let ka_max = if app.keepalive_max_requests > 0 { app.keepalive_max_requests } else { ASYNC_MAX_KEEPALIVE_REQS };
    var served: i64 = 0;
    loop {
        if kboot_http::async_server_is_draining(srv) || is_cancelled() {
            kboot_http::async_server_begin_drain(srv);
            break;
        }
        if max_requests > 0 && served >= max_requests { break; }
        using var peer = await kboot_http::async_server_accept_lease_async(srv, accept_poll_ms);
        if !kboot_http::async_peer_valid(peer) { continue; }
        var carry: u8[>..] = [];
        var reqs_on_conn: i32 = 0;
        loop {
            if kboot_http::async_server_is_draining(srv) || is_cancelled() { break; }
            if max_requests > 0 && served >= max_requests { break; }
            using var req = kboot_http::Request { .. };
            var client_ka = false;
            let rc = await kboot_http::read_request_async_ka(peer.fd, ka_timeout, carry, req, client_ka);
            if rc != 1 { break; }
            reqs_on_conn += 1;
            using var resp = kboot_http::Response { .. };
            await handle_app_request(app, db, ctx, rl, metrics, req, resp);
            served += 1;
            let draining = kboot_http::async_server_is_draining(srv) || is_cancelled();
            let hit_limit = max_requests > 0 && served >= max_requests;
            let keep_alive = app.keepalive_enabled && client_ka && !draining && !hit_limit && reqs_on_conn < ka_max;
            let is_head = req.method[..req.method_len] == "HEAD";
            if !(await kboot_http::write_response_async_ka(peer.fd, resp, keep_alive, is_head, ka_timeout)) { break; }
            if !keep_alive { break; }
        }
    }
    let _ = await kboot_http::async_server_wait_drained(srv, 3000);
    return served;
}

// Concurrent structured-concurrency HTTP/1.1 server loop built on `task_scope()` + `scope.spawn(..., max_concurrency)`.
// Every accepted connection runs in its own async task with deterministic `using` peer/req/resp disposal and graceful drain!
fn serve_concurrent_loop<Ctx>(srv: kboot_http::AsyncServerHandle, app: AppSettings,
                              db: kboot_orm::Db, ctx: Ctx,
                              max_requests: i64 = 0, max_concurrency: i64 = 256,
                              accept_poll_ms: i32 = 50) -> i64 {
    using var rl = kboot_http::throttle_limiter_new();
    using var metrics = kboot_http::metrics_handle_new();
    let lfd = if srv.ptr != 0 { ffi::atomic_load_i64(srv.ptr + 0) } else { -1 };
    var accepted: i64 = 0;
    task_scope() { scope =>
        loop {
            if kboot_http::async_server_is_draining(srv) || is_cancelled() {
                kboot_http::async_server_begin_drain(srv);
                break;
            }
            if max_requests > 0 && accepted >= max_requests { break; }
            // When idle, park on the listener up to accept_poll_ms; when peers are active,
            // only accept if a new connection is already queued so we never stall active tasks.
            let want_accept = scope.active() == 0 || (lfd > 0 && net::poll_read(lfd, 0) == 1);
            if want_accept {
                let peer = kboot_http::async_server_accept_lease_async(srv, accept_poll_ms).join();
                if kboot_http::async_peer_valid(peer) {
                    let _ = scope.spawn(serve_peer_task(peer, app, db, ctx, rl, metrics), max_concurrency);
                    accepted += 1;
                }
            }
            var steps: i64 = 0;
            while scope.active() > 0 && steps < 8 {
                let _ = scope.step();
                steps += 1;
            }
            if scope.active() > 0 {
                let _ = scope.wait_for(1);
            }
        }
        scope.join_all();
    }
    let _ = kboot_http::async_server_wait_drained(srv, 3000).join();
    return accepted;
}

// Compile-time discovery for `@OnStart` / `@OnStartSync` in `namespace kboot_lifecycle`.
// Runs strictly BEFORE opening the HTTP listener; returns false to abort startup cleanly.
async fn run_startup_hooks<Ctx>(ctx: const Ctx&) -> bool {
    const for <FnName, Hook, Meta> in decorated<kboot_config::OnStart, namespace kboot_lifecycle> {
        let _ = FnName; let _ = Meta;
        if !(await Hook(ctx)) { return false; }
    }
    const for <FnName, Hook, Meta> in decorated<kboot_config::OnStartSync, namespace kboot_lifecycle> {
        let _ = FnName; let _ = Meta;
        if !Hook(ctx) { return false; }
    }
    return true;
}

// Compile-time discovery for `@OnShutdown` / `@OnShutdownSync` in `namespace kboot_lifecycle`.
// Runs strictly AFTER `async_server_wait_drained` confirms 0 active connections.
async fn run_shutdown_hooks<Ctx>(ctx: const Ctx&) {
    const for <FnName, Hook, Meta> in decorated<kboot_config::OnShutdown, namespace kboot_lifecycle> {
        let _ = FnName; let _ = Meta;
        await Hook(ctx);
    }
    const for <FnName, Hook, Meta> in decorated<kboot_config::OnShutdownSync, namespace kboot_lifecycle> {
        let _ = FnName; let _ = Meta;
        Hook(ctx);
    }
}

// Launch a complete Async-First KBoot application in one call!
// Lifecycle order (verified by specs/tla/GracefulLifecycle.tla):
//   @OnStart hooks -> open listener -> serve_concurrent_loop -> drain to 0 peers -> @OnShutdown hooks.
async fn serve_app<Ctx>(app: AppSettings, db: kboot_orm::Db, ctx: Ctx,
                        max_concurrency: i64 = 256) -> i32 {
    install_cancel_handlers();
    if !(await run_startup_hooks(ctx)) { return 1; }
    using var srv = kboot_http::async_server_open_using(app.host[..], app.port);
    if !kboot_http::async_server_valid(srv) {
        await run_shutdown_hooks(ctx);
        return 1;
    }
    let actual_port = kboot_http::async_server_port(srv);
    let logger = kboot_config::Logger { component: app.name, min_level: kboot_config::LOG_INFO, json_format: false };
    var msg: u8[>..] = [];
    format(msg, "listening on http://", app.host[..], ":", actual_port,
           " (framework=kboot, runtime=async-first, max_concurrency=", max_concurrency, ")");
    logger.info(msg[..], "");
    let _ = serve_concurrent_loop(srv, app, db, ctx, 0, max_concurrency, 50);
    await run_shutdown_hooks(ctx);
    return 0;
}

// ---------------------------------------------------------------------------
// Zero-Boilerplate In-Memory Async/CQRS Test Harness (`TestApp` + `using var`)
// ---------------------------------------------------------------------------

struct TestApp {
    app: AppSettings = AppSettings { .. },
    db: kboot_orm::Db = kboot_orm::Db { .. },
    rl: kboot_http::ThrottleLimiter = kboot_http::ThrottleLimiter { .. },
    metrics: kboot_http::MetricsHandle = kboot_http::MetricsHandle { .. },
    bearer_token: u8[..255] = "",
    traceparent: u8[..63] = "",
    ready: bool = false,
}

// Open an isolated `:memory:` DB, run `bootstrap_app(db)`, and allocate lock-free test limiter + metrics.
fn test_app_open(name: const u8[:], version: const u8[:]) -> TestApp {
    let app = configure(name, version);
    let db = kboot_orm::db_open_using(":memory:");
    if db.handle == 0 { return TestApp { app: app, ready: false, .. }; }
    let berr = bootstrap_app(db);
    if !berr.is_ok() {
        var d2 = db;
        kboot_orm::db_close(d2);
        return TestApp { app: app, ready: false, .. };
    }
    return TestApp {
        app: app,
        db: db,
        rl: kboot_http::throttle_limiter_new(),
        metrics: kboot_http::metrics_handle_new(),
        bearer_token: "",
        traceparent: "",
        ready: true,
    };
}

fn dispose(t: TestApp&) {
    kboot_http::dispose(t.rl);
    kboot_http::dispose(t.metrics);
    kboot_orm::dispose(t.db);
    t.ready = false;
}

fn with_bearer(t: TestApp&, token: const u8[:]) -> TestApp& {
    t.bearer_token = kboot_ddd::clip(token, 255);
    return t;
}

fn with_traceparent(t: TestApp&, tp: const u8[:]) -> TestApp& {
    t.traceparent = kboot_ddd::clip(tp, 63);
    return t;
}

async fn test_app_send<Ctx>(t: const TestApp&, ctx: const Ctx&, method: const u8[:],
                            path: const u8[:], body: const u8[:], resp_out: kboot_http::Response&) {
    using var req = kboot_http::make_request(method, path);
    if body.len > 0 {
        kboot_http::req_set_body(req, body);
        kboot_http::req_set_header(req, "Content-Type", "application/json");
    }
    if t.bearer_token.len > 0 {
        var auth: u8[>..] = [];
        format(auth, "Bearer ", t.bearer_token[..]);
        kboot_http::req_set_header(req, "Authorization", auth[..]);
    }
    if t.traceparent.len > 0 {
        kboot_http::req_set_header(req, "traceparent", t.traceparent[..]);
    }
    await handle_app_request(t.app, t.db, ctx, t.rl, t.metrics, req, resp_out);
}

async fn get<Ctx>(t: const TestApp&, ctx: const Ctx&, path: const u8[:], resp_out: kboot_http::Response&) {
    await test_app_send(t, ctx, "GET", path, "", resp_out);
}

async fn post_json<Ctx>(t: const TestApp&, ctx: const Ctx&, path: const u8[:],
                        body: const u8[:], resp_out: kboot_http::Response&) {
    await test_app_send(t, ctx, "POST", path, body, resp_out);
}

async fn delete<Ctx>(t: const TestApp&, ctx: const Ctx&, path: const u8[:], resp_out: kboot_http::Response&) {
    await test_app_send(t, ctx, "DELETE", path, "", resp_out);
}
