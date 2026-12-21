// KBoot v0.6.0 Microservice #2: API Gateway Service (deployed as 2 OS processes via ./kpm)
// Discovers live `ledger` OS processes via kboot_mesh ServiceRegistry, routes via Round-Robin
// failover RPC with X-Trace-Id + Idempotency-Key propagation, enforces CircuitBreaker, and
// relays transactional Outbox events as HMAC-SHA256 signed webhooks.

import std;
import os;
import json;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_http;
import kboot_orm;
import kboot_mesh;

@Service("gateway", "0.6.0")
struct GatewayCtx {
    db: Db,
    instance_id: u8[..63] = "gateway-0",
    port: i32 = 19200,
    cb: CircuitBreaker,
    rr_cursor: i64 = 0,
}

@PostSync("/v1/proxy/debit/{id}")
fn kboot_routes::proxy_debit(ctx: GatewayCtx&, req: RequestSync&, resp: ResponseSync&) {
    let id = kboot_http::req_param(req, "id");
    let trace_id = kboot_http::req_header(req, "X-Trace-Id");
    let idem_key = kboot_http::req_header(req, "Idempotency-Key");

    var path: u8[>..] = [];
    format(path, "/v1/accounts/", id, "/debit");

    var st: i32 = 0;
    var rbody: u8[>..] = [];
    let err = kboot_mesh::rpc_call_raw(
        ctx.db, "ledger", "POST", path[..], req.body[..],
        trace_id, idem_key, "", ctx.cb, ctx.rr_cursor, 1500, 3, st, rbody
    );
    if kboot_ddd::is_err(err) {
        var out: u8[>..] = [];
        format(out, "{\"error\":"); json::format_string(out, err.code[..]);
        format(out, ",\"cb_state\":", ctx.cb.state,
               ",\"failure_count\":", ctx.cb.failure_count,
               ",\"gateway\":");
        json::format_string(out, ctx.instance_id[..]);
        out.push('}');
        kboot_http::resp_json(resp, if st > 0 { st } else { 503 }, out[..]);
        return;
    }
    kboot_http::resp_json(resp, st, rbody[..]);
}

@PostSync("/v1/relay/tick")
fn kboot_routes::relay_tick(ctx: GatewayCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = req;
    var relayed: i64 = 0;
    var failed: i64 = 0;
    for _ in 50 {
        let r, _ = kboot_mesh::mesh_relay_outbox_once(
            ctx.db, "ledger", "/v1/webhooks/events", "mesh-wh-secret",
            ctx.cb, ctx.rr_cursor, kboot_ddd::now_ms(), 5000, 3
        );
        if r == 1 { relayed += 1; }
        else if r < 0 { failed += 1; break; }
        else { break; }
    }
    var out: u8[>..] = [];
    format(out, "{\"relayed\":", relayed, ",\"failed\":", failed, ",\"gateway\":");
    json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

@GetSync("/v1/mesh/state")
fn kboot_routes::mesh_state(ctx: GatewayCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = req;
    var list: ServiceInstance[>..<] = [];
    let n = kboot_mesh::service_discover_healthy(ctx.db, "ledger", kboot_ddd::now_ms(), list);
    var out: u8[>..] = [];
    format(out, "{\"healthy_ledgers\":", n,
           ",\"cb_state\":", ctx.cb.state,
           ",\"failure_count\":", ctx.cb.failure_count,
           ",\"gateway\":");
    json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

fn gateway_step(app: const kboot::AppSettings&, ctx: GatewayCtx&,
                rl: RateLimiter&, metrics: kboot_config::Metrics&,
                is_tick: bool, req: RequestSync&, resp: ResponseSync&, now: i64) {
    if is_tick {
        let _ = kboot_mesh::service_heartbeat(ctx.db, "gateway", ctx.instance_id[..], 10000, now);
        return;
    }
    kboot::handle_app_request_sync(app, ctx.db, ctx, rl, metrics, req, resp) { c, rq, rs, role =>
        let _ = c; let _ = rq; let _ = rs; let _ = role;
        true
    };
}

fn main() {
    var cfg = kboot_config::Config { .. };
    let proc_num = kboot_config::config_get_int(cfg, "KPM_PROCESS_NUM", 0) as! i32;
    let base_port = kboot_config::config_get_int(cfg, "BASE_PORT", 19200) as! i32;
    let port = base_port + proc_num;

    var dbp: u8[>..] = [];
    kboot_config::config_get(cfg, "DATABASE_PATH", "kpm_race.db", dbp);

    using var db = kboot_orm::db_open_using(dbp[..]);
    if db.handle == 0 { exit(2); }
    let _ = kboot::bootstrap_storage(db);

    var iid: u8[>..] = [];
    format(iid, "gateway-", proc_num);

    var app = kboot::configure("gateway-svc", "0.6.0");
    app.host = "127.0.0.1";
    app.port = port;
    app.db_path = kboot_ddd::clip(dbp[..], 255);

    let _ = kboot_mesh::service_register(db, "gateway", iid[..], "127.0.0.1", port, 10000, kboot_ddd::now_ms());
    defer { let _ = kboot_mesh::service_deregister(db, "gateway", iid[..]); };

    var ctx = GatewayCtx {
        db: db,
        instance_id: kboot_ddd::clip(iid[..], 63),
        port: port,
        cb: CircuitBreaker {
            failure_threshold: 3,
            reset_timeout_ms: 1200,
            half_open_max_probes: 1,
            success_threshold: 1,
            ..
        },
        rr_cursor: proc_num,
    };
    var rl = RateLimiter { .. };
    var metrics = kboot_config::Metrics { .. };

    let rc = kboot::serve_forever(app, 200) { is_tick, req, resp, now =>
        gateway_step(app, ctx, rl, metrics, is_tick, req, resp, now);
    };
    exit(rc);
}
