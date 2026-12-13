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
    version: u8[..31] = "0.6.0",
    host: u8[..63] = "0.0.0.0",
    port: i32 = 8000,
    db_path: u8[..255] = ":memory:",
    cors_origins: u8[..255] = "*",
    jwt_secret: u8[..127] = "",
    max_body_bytes: i64 = 52428800,
    keepalive_enabled: bool = true,
    keepalive_max_requests: i32 = 1000,
    keepalive_timeout_ms: i32 = 5000,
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

// Run multiplexed non-blocking HTTP/1.1 Keep-Alive reactor (up to 64 concurrent keep-alive
// connections without head-of-line blocking), periodic tick hook, and OS signal cancellation.
// Callback signature: `{ is_tick, req, resp, now => ... }`.
// Important: call a helper function inside `OnStep` rather than using `return;` directly.
fn serve_forever<OnStep>(app: const AppSettings&, tick_interval_ms: i32) -> i32 {
    install_cancel_handlers();
    let listener = net::listen_tcp(app.host[..], app.port);
    if listener <= 0 { return 1; }
    defer net::close(listener);

    let scfg = server_config(app);
    let logger = kboot_config::Logger { component: app.name, min_level: kboot_config::LOG_INFO, json_format: false };
    let actual_port = net::local_port(listener);
    var msg: u8[>..] = [];
    format(msg, "listening on http://", app.host[..], ":", actual_port, " (framework=kboot, keepalive=", scfg.keepalive_enabled, ")");
    kboot_config::log_emit(logger, kboot_config::LOG_INFO, msg[..], "");

    var last_tick = kboot_ddd::now_ms();
    let accept_timeout: i32 = if tick_interval_ms > 0 && tick_interval_ms < 250 { tick_interval_ms } else { 250 };
    var req = kboot_http::Request { .. };
    var resp = kboot_http::Response { .. };
    var read_buf: u8[>..] = [];
    var wire_buf: u8[>..] = [];

    // Pool of up to 64 active Keep-Alive connections (no HoL blocking across concurrent clients)
    var peers: i64[64] = [-1; 64];
    var peer_served: i32[64] = [0; 64];
    var peer_active_ms: i64[64] = [0; 64];
    var active_count: i64 = 0;

    while !is_cancelled() {
        // 1. Accept new connections (block up to accept_timeout when idle; 0ms non-blocking when busy)
        let wait_ms: i32 = if active_count == 0 { accept_timeout } else { 0 };
        var accepted = net::accept(listener, wait_ms);
        while accepted > 0 {
            let _ = net::set_timeout(accepted, scfg.read_timeout_ms, scfg.write_timeout_ms);
            if active_count < 64 {
                var placed = false;
                for i in 64 {
                    if peers[i] <= 0 {
                        peers[i] = accepted;
                        peer_served[i] = 0;
                        peer_active_ms[i] = kboot_ddd::now_ms();
                        active_count += 1;
                        placed = true;
                        break;
                    }
                }
                if !placed { net::close(accepted); }
            } else {
                // Pool full: serve one request immediately and close gracefully
                var tmp_s: i32 = 0;
                read_buf.clear();
                let _ = kboot_http::serve_step(accepted, scfg, read_buf, wire_buf, req, resp, tmp_s) { rq, rs =>
                    let req_now = kboot_ddd::now_ms();
                    OnStep(false, rq, rs, req_now);
                };
                net::close(accepted);
            }
            accepted = net::accept(listener, 0);
        }

        // 2. Poll and serve ready active connections (burst up to 32 pipelined/sequential requests per turn)
        var did_work = false;
        let sweep_now = kboot_ddd::now_ms();
        for i in 64 {
            let p = peers[i];
            if p <= 0 { continue; }
            let rdy = net::poll_read(p, 0);
            if rdy > 0 {
                did_work = true;
                var burst: i32 = 0;
                var alive = true;
                while alive && burst < 32 {
                    if burst > 0 && read_buf.len == 0 && net::poll_read(p, 0) <= 0 { break; }
                    var sv = peer_served[i];
                    let keep = kboot_http::serve_step(p, scfg, read_buf, wire_buf, req, resp, sv) { rq, rs =>
                        let req_now = kboot_ddd::now_ms();
                        OnStep(false, rq, rs, req_now);
                    };
                    peer_served[i] = sv;
                    burst += 1;
                    if keep <= 0 {
                        alive = false;
                        read_buf.clear();
                    }
                }
                if !alive {
                    net::close(p);
                    peers[i] = -1;
                    peer_served[i] = 0;
                    active_count -= 1;
                } else {
                    peer_active_ms[i] = kboot_ddd::now_ms();
                    if read_buf.len > 0 {
                        // Drain any remaining pipelined bytes already in read_buf before switching peer
                        while read_buf.len > 0 && alive {
                            var sv2 = peer_served[i];
                            let keep2 = kboot_http::serve_step(p, scfg, read_buf, wire_buf, req, resp, sv2) { rq, rs =>
                                let req_now = kboot_ddd::now_ms();
                                OnStep(false, rq, rs, req_now);
                            };
                            peer_served[i] = sv2;
                            if keep2 <= 0 {
                                alive = false;
                                read_buf.clear();
                            }
                        }
                        if !alive {
                            net::close(p);
                            peers[i] = -1;
                            peer_served[i] = 0;
                            active_count -= 1;
                        }
                    }
                }
            } else if rdy < 0 || (sweep_now - peer_active_ms[i] >= scfg.keepalive_timeout_ms) {
                net::close(p);
                peers[i] = -1;
                peer_served[i] = 0;
                active_count -= 1;
            }
        }

        // 3. Yield briefly when all active keep-alive clients are idle:
        //    - With 1 active client, wait directly on its socket (`poll_read(sole, 1)`) so the
        //      next keep-alive request wakes in ~10us instead of sleeping 1ms on the listener!
        //    - With >1 active clients, wait 1ms on listener to pick up new arrivals immediately.
        if active_count > 0 && !did_work {
            if active_count == 1 {
                for i in 64 {
                    if peers[i] > 0 {
                        let _ = net::poll_read(peers[i], 1);
                        break;
                    }
                }
            } else {
                let p_new = net::accept(listener, 1);
                if p_new > 0 {
                    let _ = net::set_timeout(p_new, scfg.read_timeout_ms, scfg.write_timeout_ms);
                    var placed = false;
                    for i in 64 {
                        if peers[i] <= 0 {
                            peers[i] = p_new;
                            peer_served[i] = 0;
                            peer_active_ms[i] = kboot_ddd::now_ms();
                            active_count += 1;
                            placed = true;
                            break;
                        }
                    }
                    if !placed { net::close(p_new); }
                }
            }
        }

        // 4. Periodic maintenance / automation tick (never blocked by idle keep-alive clients)
        let now = kboot_ddd::now_ms();
        if tick_interval_ms > 0 && now - last_tick >= tick_interval_ms {
            last_tick = now;
            OnStep(true, req, resp, now);
        }
    }

    for i in 64 {
        if peers[i] > 0 { net::close(peers[i]); }
    }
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
