// Full-Stack End-to-End Test for KBoot v0.4.0 Declarative Decorator Architecture
// Exercises ALL 5 compile-time auto-discovery namespaces & AOP wrappers over live TCP HTTP/1.1 + SQLite WAL:
//   1. namespace kboot_models    (@Table/@Column/@PrimaryKey/@Indexed -> auto_migrate_models, insert/find/paginate/delete)
//   2. namespace kboot_routes    (@GetSync/@PostSync/@PatchSync/@DeleteSync/@RequireAuthSync/@RequireRoleSync/@ThrottleSync/@CacheControlSync/@DeprecatedSync/@OpenApiSync)
//   3. Zero-Macro Struct<->JSON  (@JsonName/@JsonIgnore/@Sensitive + bind_and_validate + resp_json_struct)
//   4. AOP Wrappers              (@kboot_config::Traced sync wrap + @kboot_config::TracedAsync async wrap)
//   5. namespace kboot_listeners (@kboot_ddd::EventListener exact + wildcard "*")
//   6. namespace kboot_jobs      (@kboot_queue::JobSync auto-worker + @kboot_queue::ScheduledSync minute-deduped cron)
//   7. namespace kboot_workflows (@kboot_workflow::WorkflowDefSync auto-dispatch + signal resume)
//   8. Built-in /openapi.json (OpenAPI 3.1.0), /_routes, /health, /ready, /metrics

import std;
import net;
import json;
import kboot from "..";
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_queue;
import kboot_workflow;

// ---------------------------------------------------------------------------
// 1. Declarative ORM Model & DDD Aggregate (`namespace kboot_models`)
// ---------------------------------------------------------------------------

@kboot_ddd::Aggregate("Order", "billing")
@kboot_orm::Table("orders")
struct kboot_models::OrderRow {
    @kboot_orm::PrimaryKey
    @kboot_orm::Column("id", "TEXT", false)
    id: u8[..63] = "",

    @kboot_orm::Indexed
    @kboot_orm::Column("customer_email", "TEXT", false)
    customer_email: u8[..127] = "",

    @kboot_orm::Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,

    @kboot_orm::Column("status", "TEXT", false)
    status: u8[..31] = "created",
}

// ---------------------------------------------------------------------------
// 2. Typed RequestSync/ResponseSync DTOs with Validation & JSON Field Decorators
// ---------------------------------------------------------------------------

struct CreateOrderDto {
    @kboot_validation::Required
    @kboot_validation::Email
    @kboot_validation::JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @kboot_validation::Range(1, 10000000)
    @kboot_validation::JsonName("amountCents")
    amount_cents: i64 = 0,
}

struct OrderResponseDto {
    id: u8[..63] = "",
    @kboot_validation::JsonName("customerEmail")
    customer_email: u8[..127] = "",
    @kboot_validation::JsonName("amountCents")
    amount_cents: i64 = 0,
    status: u8[..31] = "created",
    @kboot_validation::Sensitive
    internal_card_token: u8[..63] = "tok_live_secret_must_never_leak",
    @kboot_validation::JsonIgnore
    internal_debug_seq: i64 = 999,
}

// ---------------------------------------------------------------------------
// 3. Shared App Context
// ---------------------------------------------------------------------------

struct TestAppCtx {
    db: kboot_orm::Db,
    jwt_secret: u8[..63] = "v040-decorator-jwt-secret",
    events_exact: i64 = 0,
    events_wild: i64 = 0,
    jobs_processed: i64 = 0,
    cron_ticks: i64 = 0,
    wf_completed: i64 = 0,
}

// ---------------------------------------------------------------------------
// 4. Sync & Async AOP `@Traced` Wrappers
// ---------------------------------------------------------------------------

@kboot_config::TracedSync("billing.compute_fee")
fn compute_fee(amount_cents: i64) -> i64 {
    return (amount_cents * 3) / 100;
}

@kboot_config::Traced("billing.async_quote")
async fn async_quote(base: i64) -> i64 {
    await yield_now();
    return base + 42;
}

// ---------------------------------------------------------------------------
// 5. Declarative DDD Event Listeners (`namespace kboot_listeners`)
// ---------------------------------------------------------------------------

@kboot_ddd::EventListenerSync("order.created")
fn kboot_listeners::on_order_created(ctx: TestAppCtx&, rec: const kboot_ddd::DomainEventRecord&, payload_json: const u8[:]) {
    let _ = rec; let _ = payload_json;
    ctx.events_exact += 1;
}

@kboot_ddd::EventListenerSync("*")
fn kboot_listeners::on_any_event(ctx: TestAppCtx&, rec: const kboot_ddd::DomainEventRecord&, payload_json: const u8[:]) {
    let _ = rec; let _ = payload_json;
    ctx.events_wild += 1;
}

// ---------------------------------------------------------------------------
// 6. Declarative Jobs & Cron Schedules (`namespace kboot_jobs`)
// ---------------------------------------------------------------------------

@kboot_queue::JobSync("billing", 3)
fn kboot_jobs::charge_order(db: const kboot_orm::Db&, ctx: TestAppCtx&,
                            job: kboot_queue::ClaimedJob, payload: const u8[:]) -> kboot_ddd::DomainError {
    let _ = db; let _ = job;
    if find(payload, "fail") >= 0 {
        return kboot_ddd::err_infra("charge_declined", "card declined");
    }
    ctx.jobs_processed += 1;
    return kboot_ddd::ok_err();
}

@kboot_queue::ScheduledSync("*/5 * * * *", "sweep_orders")
fn kboot_jobs::sweep_orders(db: const kboot_orm::Db&, ctx: TestAppCtx&, now_ms: i64) {
    let _ = db; let _ = now_ms;
    ctx.cron_ticks += 1;
}

// ---------------------------------------------------------------------------
// 7. Declarative Workflows (`namespace kboot_workflows`)
// ---------------------------------------------------------------------------

@kboot_workflow::WorkflowDefSync("order_fulfillment", 1)
fn kboot_workflows::order_fulfillment(db: const kboot_orm::Db&, ctx: TestAppCtx&, workflow_id: const u8[:]) -> bool {
    var s1: u8[>..] = [];
    let ok1 = kboot_workflow::wf_step(db, workflow_id, "reserve_stock", s1) { out =>
        out.append("{\"reserved\":true}");
        true
    };
    if !ok1 { return false; }
    var sig: u8[>..] = [];
    if !kboot_workflow::wf_wait_signal(db, workflow_id, "payment.settled", sig) {
        return false;
    }
    let _ = kboot_workflow::wf_complete(db, workflow_id, sig[..]);
    ctx.wf_completed += 1;
    return true;
}

// ---------------------------------------------------------------------------
// 8. Declarative HTTP Controllers (`namespace kboot_routes`)
// Notice: `a_get_order` (/v1/orders/{id}) is alphabetically BEFORE `z_orders_summary`
// (/v1/orders/summary) to prove 3-pass specificity ordering (static beats param!).
// ---------------------------------------------------------------------------

@kboot_http::GetSync("/v1/orders/{id}")
@kboot_http::OpenApiSync("Get order by ID", "Orders")
fn kboot_routes::a_get_order(ctx: TestAppCtx&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    let id = kboot_http::req_param(req, "id");
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::OrderRow>(ctx.db, id, row);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    if !found { kboot_http::resp_error(resp, kboot_ddd::err_not_found("order", id)); return; }
    kboot_http::resp_json(resp, 200, row[..]);
}

@kboot_http::GetSync("/v1/orders/summary")
@kboot_http::CacheControlSync("public, max-age=60")
@kboot_http::DeprecatedSync("Use /v2/orders/summary")
@kboot_http::OpenApiSync("Orders summary", "Orders")
fn kboot_routes::z_orders_summary(ctx: TestAppCtx&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    let _ = ctx; let _ = req;
    kboot_http::resp_json(resp, 200, "{\"summary\":\"ok\",\"static_priority\":true}");
}

@kboot_http::GetSync("/v1/orders")
@kboot_http::OpenApiSync("List paginated orders", "Orders")
fn kboot_routes::list_orders(ctx: TestAppCtx&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    let _ = req;
    var page_json: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::OrderRow>(ctx.db, "id", false, 1, 10, page_json);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    kboot_http::resp_json(resp, 200, page_json[..]);
}

@kboot_http::PostSync("/v1/orders")
@kboot_http::RequireRoleSync("member")
@kboot_http::ThrottleSync(2, 60000)
@kboot_http::OpenApiSync("Create order", "Orders")
fn kboot_routes::create_order(ctx: TestAppCtx&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    var input = CreateOrderDto { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    let fee = compute_fee(input.amount_cents);
    let oid = kboot_ddd::entity_id_new("ord");
    let row = kboot_models::OrderRow {
        id: oid.raw,
        customer_email: input.customer_email,
        amount_cents: input.amount_cents + fee,
        status: "created",
    };
    let ierr = kboot_orm::insert_model(ctx.db, row);
    if kboot_ddd::is_err(ierr) { kboot_http::resp_error(resp, ierr); return; }

    // Emit DDD domain event through UoW -> compile-time @EventListener fan-out!
    var events = kboot_ddd::EventCollector { .. };
    var uow = kboot_ddd::UnitOfWork { .. };
    let _ = kboot_ddd::uow_begin(uow);
    let meta = kboot_ddd::aggregate_create("ord");
    let corr = kboot_ddd::correlation_new("human", input.customer_email[..], "");
    let _ = kboot_ddd::collector_record(events, "order.created", "Order", meta, corr, "{}");
    let _ = kboot_ddd::uow_stage_events(uow, events);
    let _ = kboot_ddd::uow_commit(uow);
    let _ = kboot_ddd::uow_dispatch_listeners_sync(uow, ctx);

    let out = OrderResponseDto {
        id: row.id,
        customer_email: row.customer_email,
        amount_cents: row.amount_cents,
        status: row.status,
        ..
    };
    kboot_http::resp_json_struct(resp, 201, out);
}

@kboot_http::DeleteSync("/v1/orders/{id}")
@kboot_http::RequireRoleSync("admin")
@kboot_http::OpenApiSync("Delete order", "Orders")
fn kboot_routes::delete_order(ctx: TestAppCtx&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    let id = kboot_http::req_param(req, "id");
    let deleted, err = kboot_orm::delete_by_id<kboot_models::OrderRow>(ctx.db, id);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    if !deleted { kboot_http::resp_error(resp, kboot_ddd::err_not_found("order", id)); return; }
    kboot_http::resp_json(resp, 200, "{\"deleted\":true}");
}

// Auth callback used by `kboot::handle_app_request` / `dispatch_routes_guarded`
fn check_jwt_role(ctx: TestAppCtx&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&, min_role: const u8[:]) -> bool {
    let tok = kboot_http::req_bearer(req);
    if tok.len == 0 {
        kboot_http::resp_error(resp, kboot_ddd::err_unauthorized("missing bearer token"));
        return false;
    }
    var claims: u8[>..] = [];
    if !kboot_auth::jwt_verify_hs256(tok, ctx.jwt_secret[..], kboot_ddd::now_sec(), claims) {
        kboot_http::resp_error(resp, kboot_ddd::err_unauthorized("invalid bearer token"));
        return false;
    }
    if min_role.len > 0 {
        var role: u8[>..] = [];
        var r = json::reader(claims[..]);
        var scratch: u8[>..] = [];
        json::each_member(r) { k =>
            if k == "role" && json::peek(r) == '"' {
                role.append(json::read_string(r, scratch));
            } else {
                json::skip(r);
            }
        }
        if !kboot_auth::role_at_least(role[..], min_role) {
            kboot_http::resp_error(resp, kboot_ddd::err_forbidden("insufficient role"));
            return false;
        }
    }
    return true;
}

fn do_http(listener: i64, port: i32, scfg: const kboot_http::ServerConfig&,
           app: const kboot::AppSettings&, ctx: TestAppCtx&,
           rl: kboot_http::RateLimiter&, metrics: kboot_config::Metrics&,
           method: const u8[:], target: const u8[:], headers: const u8[:],
           body: const u8[:], raw_out: u8[>..]&) {
    let c = net::connect_tcp("127.0.0.1", port, 1000);
    assert(c > 0);
    let p = net::accept(listener, 1000);
    assert(p > 0);
    var wire: u8[>..] = [];
    format(wire, method, " ", target, " HTTP/1.1\r\nHost: localhost\r\n");
    if headers.len > 0 { wire.append(headers); }
    if body.len > 0 || method == "POST" {
        format(wire, "Content-Type: application/json\r\nContent-Length: ", body.len, "\r\n");
    }
    wire.append("\r\n");
    wire.append(body);
    assert(net::write_all(c, wire[..]));
    kboot_http::serve_one(p, scfg) { req, resp =>
        kboot::handle_app_request_sync(app, ctx.db, ctx, rl, metrics, req, resp) { c2, rq, rs, r =>
            check_jwt_role(c2, rq, rs, r)
        };
    }
    net::close(p);
    loop {
        let n = net::read(c, raw_out, 8192);
        if n <= 0 { break; }
    }
    net::close(c);
}

fn main() {
    var app = kboot::configure("OrdersAPI", "0.4.0");
    app.trust_proxy = true;
    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);

    // 1. One-line bootstrap_app auto-migrates framework tables + ALL @Table structs in kboot_models!
    assert(!kboot_ddd::is_err(kboot::bootstrap_app(db)));

    var ctx = TestAppCtx { db: db, .. };
    var rl = kboot_http::RateLimiter { .. };
    var metrics = kboot_config::Metrics { .. };

    let listener = net::listen_tcp("127.0.0.1", 0);
    assert(listener > 0);
    defer net::close(listener);
    let port = net::local_port(listener);
    let scfg = kboot::server_config(app);

    // Mint member & admin JWTs
    let exp = kboot_ddd::now_sec() + 3600;
    var mc: u8[>..] = []; format(mc, "{\"sub\":\"u1\",\"role\":\"member\",\"exp\":", exp, "}");
    var ac: u8[>..] = []; format(ac, "{\"sub\":\"u2\",\"role\":\"admin\",\"exp\":", exp, "}");
    var member_jwt: u8[>..] = []; kboot_auth::jwt_sign_hs256(mc[..], ctx.jwt_secret[..], member_jwt);
    var admin_jwt: u8[>..] = []; kboot_auth::jwt_sign_hs256(ac[..], ctx.jwt_secret[..], admin_jwt);
    var member_hdr: u8[>..] = []; format(member_hdr, "Authorization: Bearer ", member_jwt[..], "\r\n");
    var admin_hdr: u8[>..] = []; format(admin_hdr, "Authorization: Bearer ", admin_jwt[..], "\r\n");

    // 2. Route Specificity (static /v1/orders/summary beats parameterized /v1/orders/{id}!) + @CacheControlSync + @DeprecatedSync
    var r_sum: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/v1/orders/summary", "", "", r_sum);
    assert(find(r_sum, "HTTP/1.1 200 OK") >= 0);
    assert(find(r_sum, "\"static_priority\":true") >= 0);
    assert(find(r_sum, "Cache-Control: public, max-age=60") >= 0);
    assert(find(r_sum, "Deprecation: true") >= 0);
    assert(find(r_sum, "X-Content-Type-Options: nosniff") >= 0);

    // 3. @RequireRoleSync("member") rejects anonymous 401
    var r_401: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/orders", "X-Forwarded-For: 10.0.0.1\r\n",
            "{\"customerEmail\":\"roy@kense.ai\",\"amountCents\":1000}", r_401);
    assert(find(r_401, "HTTP/1.1 401") >= 0);

    // 4. bind_and_validate rejects bad email + out-of-range amount with automatic RFC 422!
    var r_422: u8[>..] = [];
    var hdr_bad: u8[>..] = []; format(hdr_bad, member_hdr[..], "X-Forwarded-For: 10.0.0.2\r\n");
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/orders", hdr_bad[..],
            "{\"customerEmail\":\"not-an-email\",\"amountCents\":0}", r_422);
    assert(find(r_422, "HTTP/1.1 422") >= 0 && find(r_422, "\"rule\":\"email\"") >= 0 && find(r_422, "\"rule\":\"range\"") >= 0);

    // 5. Valid POST /v1/orders -> @Traced fee + ORM insert_model + @EventListener fan-out + @Sensitive/@JsonIgnore redaction!
    let trace_before = kboot_config::trace_get_call_count();
    var r_ok1: u8[>..] = [];
    var hdr_ok: u8[>..] = []; format(hdr_ok, member_hdr[..], "X-Forwarded-For: 10.0.0.3\r\n");
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/orders", hdr_ok[..],
            "{\"customerEmail\":\"roy@kense.ai\",\"amountCents\":1000}", r_ok1);
    assert(find(r_ok1, "HTTP/1.1 201 Created") >= 0);
    assert(find(r_ok1, "\"customerEmail\":\"roy@kense.ai\"") >= 0);
    assert(find(r_ok1, "\"amountCents\":1030") >= 0); // 1000 + 3% traced fee
    assert(find(r_ok1, "tok_live_secret") < 0);       // @Sensitive omitted!
    assert(find(r_ok1, "internal_debug_seq") < 0);    // @JsonIgnore omitted!
    assert(kboot_config::trace_get_call_count() == trace_before + 1);
    assert(ctx.events_exact == 1 && ctx.events_wild == 1);

    // Extract created order ID
    let id_key = find(r_ok1, "\"id\":\"");
    assert(id_key >= 0);
    let id_end = find(r_ok1[id_key + 6..], "\"");
    var oid: u8[>..] = [];
    oid.append(r_ok1[id_key + 6..id_key + 6 + id_end]);

    // 6. @ThrottleSync(2, 60000) allows 2nd request from 10.0.0.3, blocks 3rd with 429!
    var r_ok2: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/orders", hdr_ok[..],
            "{\"customerEmail\":\"alice@kense.ai\",\"amountCents\":2000}", r_ok2);
    assert(find(r_ok2, "HTTP/1.1 201 Created") >= 0);

    var r_429: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/orders", hdr_ok[..],
            "{\"customerEmail\":\"bob@kense.ai\",\"amountCents\":3000}", r_429);
    assert(find(r_429, "HTTP/1.1 429") >= 0 && find(r_429, "Retry-After: 60") >= 0);

    // 7. GET /v1/orders/{id} (ORM find_by_id_json) + GET /v1/orders (ORM paginate_model_json)
    var get_p: u8[>..] = []; format(get_p, "/v1/orders/", oid[..]);
    var r_get: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", get_p[..], "", "", r_get);
    assert(find(r_get, "HTTP/1.1 200 OK") >= 0 && find(r_get, "roy@kense.ai") >= 0);

    var r_lst: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/v1/orders", "", "", r_lst);
    assert(find(r_lst, "\"total\":2") >= 0);

    // 8. @RequireRoleSync("admin") on DELETE: member -> 403, admin -> 200 deleted!
    var r_403: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "DELETE", get_p[..], member_hdr[..], "", r_403);
    assert(find(r_403, "HTTP/1.1 403") >= 0);

    var r_del: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "DELETE", get_p[..], admin_hdr[..], "", r_del);
    assert(find(r_del, "HTTP/1.1 200 OK") >= 0 && find(r_del, "\"deleted\":true") >= 0);

    // 9. Compile-Time OpenAPI 3.1.0 & Route Manifest endpoints
    var r_oas: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/openapi.json", "", "", r_oas);
    assert(find(r_oas, "\"openapi\":\"3.1.0\"") >= 0);
    assert(find(r_oas, "\"/v1/orders\":{\"get\":") >= 0 && find(r_oas, "\"post\":") >= 0);
    assert(find(r_oas, "\"x-required-role\":\"admin\"") >= 0);
    assert(find(r_oas, "\"parameters\":[{\"name\":\"id\",\"in\":\"path\",\"required\":true,\"schema\":{\"type\":\"string\"}}]") >= 0);
    assert(find(r_oas, "\"401\":") >= 0 && find(r_oas, "\"422\":") >= 0 && find(r_oas, "\"429\":") >= 0);

    var r_rts: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/_routes", "", "", r_rts);
    assert(find(r_rts, "kboot_routes::create_order") >= 0 && find(r_rts, "\"deprecated\":true") >= 0);

    // 10. Async @TracedAsync wrapper
    let q_res = async_quote(58).join();
    assert(q_res == 100 && kboot_config::trace_get_call_count() == trace_before + 3);

    // 11. Auto-Discovered @JobSync Worker & @ScheduledSync Cron
    var jid: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_queue::enqueue(db, "billing", "charge_order", "{\"amt\":1000}", 0, 3, "", jid)));
    let worked, werr = kboot_queue::run_worker_once_sync(db, ctx, "billing", kboot_ddd::now_ms(), 30000);
    assert(!kboot_ddd::is_err(werr) && worked && ctx.jobs_processed == 1);
    assert(kboot_queue::queue_count_status(db, "billing", "completed") == 1);

    // Epoch 0 = 1970-01-01 00:00:00 UTC (minute=0 matches */5!)
    assert(kboot_queue::tick_scheduled_jobs_sync(db, ctx, 60000 * 0 + 5000) == 1);
    assert(kboot_queue::tick_scheduled_jobs_sync(db, ctx, 60000 * 0 + 25000) == 0); // same minute deduplicated!
    assert(kboot_queue::tick_scheduled_jobs_sync(db, ctx, 60000 * 3 + 5000) == 0);  // minute 3 does not match */5
    assert(kboot_queue::tick_scheduled_jobs_sync(db, ctx, 60000 * 5 + 5000) == 1);  // minute 5 matches */5!
    assert(ctx.cron_ticks == 2);

    // 12. Auto-Discovered @WorkflowDefSync + Signal Resume
    var wfid: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_workflow::wf_start(db, "order_fulfillment", "ws_1", "{}", wfid)));
    let done1, wfe1 = kboot_workflow::dispatch_workflow_sync(db, ctx, wfid[..]);
    assert(!kboot_ddd::is_err(wfe1) && !done1); // parked on signal
    assert(!kboot_ddd::is_err(kboot_workflow::wf_deliver_signal(db, wfid[..], "payment.settled", "{\"paid\":true}")));
    let done2, wfe2 = kboot_workflow::dispatch_workflow_sync(db, ctx, wfid[..]);
    assert(!kboot_ddd::is_err(wfe2) && done2 && ctx.wf_completed == 1);
    // Dispatch missing workflow ID and unknown workflow_name error branches
    let d_miss, e_dmiss = kboot_workflow::dispatch_workflow_sync(db, ctx, "wfr_does_not_exist_999");
    assert(!d_miss && kboot_ddd::is_err(e_dmiss));
    var unk_wf: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_workflow::wf_start(db, "unknown_wf_def", "ws_1", "{}", unk_wf)));
    let d_unk, e_dunk = kboot_workflow::dispatch_workflow_sync(db, ctx, unk_wf[..]);
    assert(!d_unk && kboot_ddd::is_err(e_dunk));

    // 13. Compile-Time Introspection Manifests (DDD, Models, Jobs, Workflows)
    var ddd_m: u8[>..] = []; kboot_ddd::ddd_manifest_json(ddd_m);
    var orm_m: u8[>..] = []; kboot_orm::models_manifest_json(orm_m);
    var job_m: u8[>..] = []; kboot_queue::jobs_manifest_json(job_m);
    var wf_m: u8[>..] = []; kboot_workflow::workflows_manifest_json(wf_m);
    assert(find(ddd_m, "\"name\":\"Order\"") >= 0 && find(ddd_m, "\"event\":\"order.created\"") >= 0);
    assert(find(orm_m, "\"table\":\"orders\"") >= 0);
    assert(find(job_m, "\"name\":\"charge_order\"") >= 0 && find(job_m, "\"cron\":\"*/5 * * * *\"") >= 0);
    assert(find(wf_m, "\"name\":\"order_fulfillment\"") >= 0);

    print("kboot v0.4.0 declarative decorator full-stack E2E tests passed!");
}
