// Full-Stack End-to-End Integration Test for KBoot v0.5.0
// Exercises:
//  1. Signed Temporary URLs (valid, tampered, expired) & Hierarchical Scope RBAC
//  2. Typed Query Binding (`bind_query<T>`), Form Binding (`bind_form_and_validate<T>`) & Weak ETag 304
//  3. Declarative Named Middleware (`@UseMiddlewareSync` + `@MiddlewareSync` in `namespace kboot_middleware`)
//  4. ORM Typed Hydration (`find_by_id<T>`), `update_model<T>`, `count_models<T>`, `db_transaction` (commit & rollback)
//  5. Durable TTL Cache (`cache_put`/`cache_get`/`cache_increment`/`cache_forget`/`cache_prune_expired`)
//  6. Lease-Fenced `DistributedLock` (acquire, conflict, renew, expiry steal + epoch bump, stale release/renew rejection!)
//  7. Live TCP RFC 6455 `WsHub` Room Broadcast across 2 real connected WebSocket sockets!
//  8. Unqualified `import kboot.prelude;` bare decorators throughout!

import std;
import net;
import kboot from "..";
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_realtime;

@Table("products")
struct kboot_models::Product {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("sku", "TEXT", false)
    sku: u8[..63] = "",

    @Column("price_cents", "INTEGER", false)
    price_cents: i64 = 0,

    @Column("active", "INTEGER", false)
    active: bool = true,
}

struct SearchQuery {
    page: i64 = 1,
    @JsonName("perPage")
    per_page: i64 = 20,
    q: u8[..63] = "",
    active: bool = false,
}

struct LoginForm {
    @Required @Email
    email: u8[..127] = "",
    @Required @MinLen(6)
    password: u8[..63] = "",
}

struct AppCtx {
    db: Db,
    mw_hits: i64 = 0,
}

@MiddlewareSync("require_api_key")
fn kboot_middleware::require_api_key(ctx: AppCtx&, req: RequestSync&, resp: ResponseSync&) -> bool {
    ctx.mw_hits += 1;
    let key = kboot_http::req_header(req, "X-Api-Key");
    if key != "kboot-secret-key" {
        kboot_http::resp_error(resp, kboot_ddd::err_forbidden("invalid X-Api-Key"));
        return false;
    }
    kboot_http::resp_set_header(resp, "X-Middleware-Passed", "yes");
    return true;
}

@GetSync("/v1/search")
@UseMiddlewareSync("require_api_key")
fn kboot_routes::search_products(ctx: AppCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = ctx;
    var q = SearchQuery { .. };
    let _ = kboot_http::bind_query(req, q);
    var out: u8[>..] = [];
    kboot_validation::to_json(q, out);
    kboot_http::resp_json_etag(req, resp, 200, out[..]);
}

@PostSync("/v1/form-login")
fn kboot_routes::form_login(ctx: AppCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = ctx;
    var form = LoginForm { .. };
    if !kboot_http::bind_form_and_validate(req, resp, form) { return; }
    kboot_http::resp_json(resp, 200, "{\"ok\":true}");
}

fn do_http(listener: i64, port: i32, scfg: const kboot_http::ServerConfig&,
           app: const kboot::AppSettings&, ctx: AppCtx&,
           rl: RateLimiter&, metrics: kboot_config::Metrics&,
           method: const u8[:], target: const u8[:], headers: const u8[:],
           body: const u8[:], raw_out: u8[>..]&) {
    let c = net::connect_tcp("127.0.0.1", port, 1000);
    assert(c > 0);
    let p = net::accept(listener, 1000);
    assert(p > 0);
    var wire: u8[>..] = [];
    format(wire, method, " ", target, " HTTP/1.1\r\nHost: localhost\r\n");
    if headers.len > 0 { wire.append(headers); }
    if body.len > 0 { format(wire, "Content-Length: ", body.len, "\r\n"); }
    wire.append("\r\n");
    wire.append(body);
    assert(net::write_all(c, wire[..]));
    kboot_http::serve_one(p, scfg) { req, resp =>
        kboot::handle_app_request_sync(app, ctx.db, ctx, rl, metrics, req, resp) { c2, rq, rs, r =>
            let _ = c2; let _ = rq; let _ = rs; let _ = r;
            true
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
    // 1. Signed Temporary URLs & Hierarchical Scope RBAC
    var signed: u8[>..] = [];
    kboot_auth::signed_url_create("/v1/downloads/report.pdf?tenant=kense", 2000, "url-secret", signed);
    assert(kboot_auth::signed_url_verify(signed[..], 1500, "url-secret"));
    assert(!kboot_auth::signed_url_verify(signed[..], 2001, "url-secret")); // expired!
    assert(!kboot_auth::signed_url_verify(signed[..], 1500, "wrong-secret"));
    var tampered: u8[>..] = [];
    format(tampered, signed[..], "x");
    assert(!kboot_auth::signed_url_verify(tampered[..], 1500, "url-secret"));

    assert(kboot_auth::scopes_allow("orders:read, billing:*", "orders:read"));
    assert(!kboot_auth::scopes_allow("orders:read, billing:*", "orders:write"));
    assert(kboot_auth::scopes_allow("orders:read, billing:*", "billing:refund"));
    assert(kboot_auth::scopes_allow("*", "anything:delete"));

    // 2. Bootstrap DB + ORM Typed Hydration, Update, Count & Transactions
    let app = kboot::configure("KBootV050", "0.5.0");
    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot::bootstrap_app(db)));

    assert(!kboot_ddd::is_err(kboot_orm::insert_model(db, kboot_models::Product {
        id: "prd_1", sku: "KBOOT-PRO", price_cents: 4900, active: true,
    })));
    var hydrated = kboot_models::Product { .. };
    let found, ferr = kboot_orm::find_by_id(db, "prd_1", hydrated);
    assert(!kboot_ddd::is_err(ferr) && found);
    assert(hydrated.sku[..] == "KBOOT-PRO" && hydrated.price_cents == 4900 && hydrated.active);

    hydrated.price_cents = 5900;
    hydrated.active = false;
    let upd_ok, uerr = kboot_orm::update_model(db, hydrated);
    assert(!kboot_ddd::is_err(uerr) && upd_ok);
    var hydrated2 = kboot_models::Product { .. };
    let f2, _ = kboot_orm::find_by_id(db, "prd_1", hydrated2);
    assert(f2 && hydrated2.price_cents == 5900 && !hydrated2.active);

    // Transaction rollback leaves count unchanged
    let tx_err = kboot_orm::db_transaction(db) {
        let _ = kboot_orm::insert_model(db, kboot_models::Product {
            id: "prd_rb", sku: "ROLLBACK", price_cents: 100, active: true,
        });
        kboot_ddd::err_conflict("abort_tx", "forcing rollback")
    };
    assert(kboot_ddd::is_err(tx_err));
    let cnt, _ = kboot_orm::count_models<kboot_models::Product>(db);
    assert(cnt == 1);

    // 3. Durable TTL Cache Store
    assert(!kboot_ddd::is_err(kboot_orm::cache_put(db, "cfg:theme", "dark", 5000, 1000)));
    var cv: u8[>..] = [];
    assert(kboot_orm::cache_get(db, "cfg:theme", 3000, cv) && cv[..] == "dark");
    cv.clear();
    assert(!kboot_orm::cache_get(db, "cfg:theme", 6000, cv)); // expired at 6000!
    assert(kboot_orm::cache_prune_expired(db, 6000) == 1);

    let c1, _ = kboot_orm::cache_increment(db, "hits:home", 1, 60000, 1000);
    let c2, _ = kboot_orm::cache_increment(db, "hits:home", 4, 60000, 1000);
    assert(c1 == 1 && c2 == 5);
    assert(kboot_orm::cache_forget(db, "hits:home"));

    // 4. Atomic Lease-Fenced Distributed Lock (Mutual Exclusion + Fencing Epoch + Stale Rejection!)
    var lock_a = DistributedLock { .. };
    var lock_b = DistributedLock { .. };
    let acq_a, e_la = kboot_orm::lock_acquire(db, "payout:batch-1", 5000, 1000, lock_a);
    assert(!kboot_ddd::is_err(e_la) && acq_a && lock_a.lease_epoch == 1);
    assert(kboot_orm::lock_fence_check(db, lock_a, 3000));

    // Concurrent client B blocked while A's lease is active
    let acq_b1, _ = kboot_orm::lock_acquire(db, "payout:batch-1", 5000, 3000, lock_b);
    assert(!acq_b1);

    // A renews lease (3000 + 5000 = 8000)
    let ren_a, _ = kboot_orm::lock_renew(db, lock_a, 5000, 3000);
    assert(ren_a && lock_a.expires_at_ms == 8000);

    // Lease expires at 9000 -> B atomically steals with monotonic lease_epoch = 2!
    let acq_b2, _ = kboot_orm::lock_acquire(db, "payout:batch-1", 5000, 9000, lock_b);
    assert(acq_b2 && lock_b.lease_epoch == 2);

    // Zombie A attempts stale renew & stale release -> BOTH REJECTED, B's lock stays intact!
    let stale_ren, _ = kboot_orm::lock_renew(db, lock_a, 5000, 9100);
    assert(!stale_ren);
    let stale_rel, _ = kboot_orm::lock_release(db, lock_a);
    assert(!stale_rel);
    assert(kboot_orm::lock_fence_check(db, lock_b, 9200));

    // Valid holder B releases cleanly; next acquisition MUST advance fencing epoch to 3 (never reset to 1!)
    let rel_b, _ = kboot_orm::lock_release(db, lock_b);
    assert(rel_b && !kboot_orm::lock_fence_check(db, lock_b, 9300));
    var lock_c = DistributedLock { .. };
    let acq_c, _ = kboot_orm::lock_acquire(db, "payout:batch-1", 5000, 9300, lock_c);
    assert(acq_c && lock_c.lease_epoch == 3);
    let rel_c, _ = kboot_orm::lock_release(db, lock_c);
    assert(rel_c);

    // 5. HTTP @UseMiddlewareSync + bind_query + Weak ETag 304 + bind_form_and_validate
    var ctx = AppCtx { db: db, .. };
    var rl = RateLimiter { .. };
    var metrics = kboot_config::Metrics { .. };
    let listener = net::listen_tcp("127.0.0.1", 0);
    assert(listener > 0);
    defer net::close(listener);
    let port = net::local_port(listener);
    let scfg = kboot::server_config(app);

    // Middleware short-circuits missing X-Api-Key with 403!
    var r_mw403: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/v1/search?page=2&perPage=50&q=kboot+pro&active=true", "", "", r_mw403);
    assert(find(r_mw403, "HTTP/1.1 403") >= 0 && ctx.mw_hits == 1);

    // Valid X-Api-Key passes middleware, binds typed query struct, returns ETag!
    var r_q200: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/v1/search?page=2&perPage=50&q=kboot+pro&active=true",
            "X-Api-Key: kboot-secret-key\r\n", "", r_q200);
    assert(find(r_q200, "HTTP/1.1 200 OK") >= 0);
    assert(find(r_q200, "X-Middleware-Passed: yes") >= 0);
    assert(find(r_q200, "\"page\":2") >= 0 && find(r_q200, "\"perPage\":50") >= 0 && find(r_q200, "\"q\":\"kboot pro\"") >= 0 && find(r_q200, "\"active\":true") >= 0);

    let et_pos = find(r_q200, "ETag: ");
    assert(et_pos >= 0);
    let et_end = find(r_q200[et_pos + 6..], "\r\n");
    var inm_hdr: u8[>..] = [];
    format(inm_hdr, "X-Api-Key: kboot-secret-key\r\nIf-None-Match: ", r_q200[et_pos + 6..et_pos + 6 + et_end], "\r\n");
    var r_q304: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "GET", "/v1/search?page=2&perPage=50&q=kboot+pro&active=true",
            inm_hdr[..], "", r_q304);
    assert(find(r_q304, "HTTP/1.1 304 Not Modified") >= 0);

    // URL-encoded form binding + validation
    var r_f422: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/form-login",
            "Content-Type: application/x-www-form-urlencoded\r\n", "email=bad&password=123", r_f422);
    assert(find(r_f422, "HTTP/1.1 422") >= 0);

    var r_f200: u8[>..] = [];
    do_http(listener, port, scfg, app, ctx, rl, metrics, "POST", "/v1/form-login",
            "Content-Type: application/x-www-form-urlencoded\r\n", "email=roy%40kense.ai&password=secret123", r_f200);
    assert(find(r_f200, "HTTP/1.1 200 OK") >= 0);

    // 6. Live TCP RFC 6455 WebSocket Room Broadcast Hub (`WsHub`)
    let ws_c1 = net::connect_tcp("127.0.0.1", port, 1000);
    let ws_s1 = net::accept(listener, 1000);
    let ws_c2 = net::connect_tcp("127.0.0.1", port, 1000);
    let ws_s2 = net::accept(listener, 1000);
    assert(ws_c1 > 0 && ws_s1 > 0 && ws_c2 > 0 && ws_s2 > 0);
    defer net::close(ws_c1); defer net::close(ws_s1);
    defer net::close(ws_c2); defer net::close(ws_s2);

    var wshub = WsHub { .. };
    kboot_realtime::ws_hub_subscribe(wshub, "room:orders", "cli_1", ws_s1);
    kboot_realtime::ws_hub_subscribe(wshub, "room:orders", "cli_2", ws_s2);
    assert(kboot_realtime::ws_hub_room_count(wshub, "room:orders") == 2);
    assert(kboot_realtime::ws_hub_broadcast_text(wshub, "room:orders", "{\"event\":\"order.paid\"}") == 2);

    var buf1: u8[>..] = []; var msg1: u8[>..] = [];
    var buf2: u8[>..] = []; var msg2: u8[>..] = [];
    assert(kboot_realtime::ws_recv_frame(ws_c1, buf1, msg1) == kboot_realtime::WS_OP_TEXT && msg1[..] == "{\"event\":\"order.paid\"}");
    assert(kboot_realtime::ws_recv_frame(ws_c2, buf2, msg2) == kboot_realtime::WS_OP_TEXT && msg2[..] == "{\"event\":\"order.paid\"}");
    assert(kboot_realtime::ws_hub_unsubscribe(wshub, ws_s1) == 1);
    assert(kboot_realtime::ws_hub_room_count(wshub, "room:orders") == 1);

    print("kboot v0.5.0 full-feature E2E tests passed!");
}
