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

struct AppSettings {
    name: u8[..63] = "KBoot App",
    version: u8[..31] = "0.1.0",
    host: u8[..63] = "0.0.0.0",
    port: i32 = 8000,
    db_path: u8[..255] = ":memory:",
    cors_origins: u8[..255] = "*",
    jwt_secret: u8[..127] = "",
    max_body_bytes: i64 = 52428800,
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
    app.port = kboot_config::config_get_int(cfg, "PORT", app.port) as! i32;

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
        ..
    };
}

// Initialize all KBoot core persistence tables (migrations, DDD outbox, queues, workflows).
fn bootstrap_storage(db: const kboot_orm::Db&) -> kboot_ddd::DomainError {
    let e1 = kboot_orm::init_framework_tables(db);
    if kboot_ddd::is_err(e1) { return e1; }
    let e2 = kboot_queue::init_queue_tables(db);
    if kboot_ddd::is_err(e2) { return e2; }
    return kboot_workflow::init_workflow_tables(db);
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

// Run blocking accept loop with periodic tick hook (for background timers/routines/queues)
// and graceful cancellation via OS signals (SIGINT / SIGTERM).
// Callback signature: `{ is_tick, req, resp, now => ... }`.
fn serve_forever<OnStep>(app: const AppSettings&, tick_interval_ms: i32) -> i32 {
    install_cancel_handlers();
    let listener = net::listen_tcp(app.host[..], app.port);
    if listener <= 0 { return 1; }
    defer net::close(listener);

    let scfg = server_config(app);
    let logger = kboot_config::Logger { component: app.name, min_level: kboot_config::LOG_INFO, json_format: false };
    let actual_port = net::local_port(listener);
    var msg: u8[>..] = [];
    format(msg, "listening on http://", app.host[..], ":", actual_port, " (framework=kboot)");
    kboot_config::log_emit(logger, kboot_config::LOG_INFO, msg[..], "");

    var last_tick = kboot_ddd::now_ms();
    let accept_timeout: i32 = if tick_interval_ms > 0 && tick_interval_ms < 500 { tick_interval_ms } else { 250 };
    var dummy_req = kboot_http::Request { .. };
    var dummy_resp = kboot_http::Response { .. };

    while !is_cancelled() {
        let peer = net::accept(listener, accept_timeout);
        if peer > 0 {
            let req_now = kboot_ddd::now_ms();
            kboot_http::serve_one(peer, scfg) { req, resp =>
                OnStep(false, req, resp, req_now);
            }
            net::close(peer);
        }
        let now = kboot_ddd::now_ms();
        if tick_interval_ms > 0 && now - last_tick >= tick_interval_ms {
            last_tick = now;
            OnStep(true, dummy_req, dummy_resp, now);
        }
    }
    return 0;
}
