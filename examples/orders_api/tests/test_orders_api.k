// Integration test for Mini-Project 1: Orders API
// Proves JWT auth guards (401/403), DTO validation (422), atomic SQLite + Queue enqueue,
// paginated list & get-by-id routes, and @Job worker execution end-to-end.
import std;
import json;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_queue;

@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("customer_email", "TEXT", false)
    customer_email: u8[..127] = "",

    @Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,

    @Column("status", "TEXT", false)
    status: u8[..31] = "created",
}

struct CreateOrderInput {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,
}

struct OrderView {
    id: u8[..63] = "",
    @JsonName("customerEmail")
    customer_email: u8[..127] = "",
    @JsonName("amountCents")
    amount_cents: i64 = 0,
    status: u8[..31] = "created",
}

struct AppCtx {
    db: Db,
    jwt_secret: u8[..127] = "test-orders-secret",
    receipts_sent: i64 = 0,
}

@Get("/v1/orders")
@RequireAuth
@OpenApi("List paginated orders", "Orders")
fn kboot_routes::list_orders(ctx: AppCtx&, req: Request&, resp: Response&) {
    let page = req.query_int("page", 1);
    let per_page = req.query_int("per_page", 20);
    var page_json: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Order>(ctx.db, "id", false, page, per_page, page_json);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(200, page_json[..]);
}

@Get("/v1/orders/{id}")
@RequireAuth
@OpenApi("Get order by ID", "Orders")
fn kboot_routes::get_order(ctx: AppCtx&, req: Request&, resp: Response&) {
    let id = req.param("id");
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, id, row);
    if !err.is_ok() { let _ = resp.error(err); return; }
    if !found { let _ = resp.error(kboot_ddd::err_not_found("order", id)); return; }
    let _ = resp.json(200, row[..]);
}

fn enqueue_receipt(db: const Db&, order: const kboot_models::Order&) -> DomainError {
    var pay: u8[>..] = [];
    format(pay, "{\"order_id\":"); json::format_string(pay, order.id[..]);
    format(pay, ",\"amount_cents\":", order.amount_cents, "}");
    var jid: u8[>..] = [];
    let _, qerr = kboot_queue::enqueue_unique(db, "default", "send_receipt", pay[..], order.id[..], 0, 3, "", jid);
    return qerr;
}

@Post("/v1/orders")
@RequireRole("operator")
@Throttle(60, 60000)
@OpenApi("Create order", "Orders")
fn kboot_routes::create_order(ctx: AppCtx&, req: Request&, resp: Response&) {
    var input = CreateOrderInput { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }
    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: kboot_ddd::clip(trim(input.customer_email[..]), 127),
        amount_cents: input.amount_cents,
        status: "created",
    };
    let tx_err = ctx.db.transaction() {
        ctx.db.insert(order).and_then() { enqueue_receipt(ctx.db, order) }
    };
    if !tx_err.is_ok() { let _ = resp.error(tx_err); return; }
    let _ = resp.json_struct(201, OrderView {
        id: order.id, customer_email: order.customer_email,
        amount_cents: order.amount_cents, status: order.status,
    });
}

@Job("default", 3)
fn kboot_jobs::send_receipt(db: const Db&, ctx: AppCtx&,
                            job: ClaimedJob, payload: const u8[:]) -> DomainError {
    let _ = db; let _ = job; let _ = payload;
    ctx.receipts_sent += 1;
    return kboot_ddd::ok_err();
}

struct RoleClaims {
    role: u8[..31] = "",
}

fn check_auth(ctx: AppCtx&, req: Request&, resp: Response&, min_role: const u8[:]) -> bool {
    let tok = req.bearer();
    var claims: u8[>..] = [];
    if tok.len == 0 || !kboot_auth::jwt_verify_hs256_strict(tok, ctx.jwt_secret[..], kboot_ddd::now_sec(), "", "", 0, claims) {
        let _ = resp.error(kboot_ddd::err_unauthorized("invalid or expired bearer token"));
        return false;
    }
    if min_role.len > 0 {
        var rc = RoleClaims { .. };
        if !kboot_validation::from_json(claims[..], rc) || (rc.role[..] != min_role && rc.role[..] != "admin") {
            let _ = resp.error(kboot_ddd::err_forbidden("insufficient role"));
            return false;
        }
    }
    return true;
}

fn fill_req(req: Request&, method: const u8[:], path: const u8[:], bearer: const u8[:], body: const u8[:]) {
    let _ = req.reset();
    req.method = kboot_ddd::clip(method, 15);
    req.path = kboot_ddd::clip(path, 511);
    req.body.append(body);
    if bearer.len > 0 {
        var auth_val: u8[>..] = [];
        format(auth_val, "Bearer ", bearer);
        req.headers.push(kboot_http::HeaderKV {
            name: "Authorization",
            value: kboot_ddd::clip(auth_val[..], 255),
        });
    }
}

fn main() {
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0);
    assert(kboot::bootstrap_app(db).is_ok());

    var app = kboot::configure("OrdersAPI", "0.7.0");
    var ctx = AppCtx { db: db, .. };
    var rl = RateLimiter { .. };
    var metrics = Metrics { .. };

    var op_tok: u8[>..] = [];
    kboot_auth::jwt_sign_hs256("{\"sub\":\"u_op\",\"role\":\"operator\",\"exp\":4000000000}", ctx.jwt_secret[..], op_tok);
    var viewer_tok: u8[>..] = [];
    kboot_auth::jwt_sign_hs256("{\"sub\":\"u_vw\",\"role\":\"viewer\",\"exp\":4000000000}", ctx.jwt_secret[..], viewer_tok);

    var req = Request { .. };
    var resp = Response { .. };

    // 1. Missing token -> 401 Unauthorized
    fill_req(req, "POST", "/v1/orders", "", "{\"customerEmail\":\"a@b.com\",\"amountCents\":100}");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 401);

    // 2. Insufficient role (viewer < operator) -> 403 Forbidden
    fill_req(req, "POST", "/v1/orders", viewer_tok[..], "{\"customerEmail\":\"a@b.com\",\"amountCents\":100}");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 403);

    // 3. Invalid payload -> 422 Unprocessable Entity
    fill_req(req, "POST", "/v1/orders", op_tok[..], "{\"customerEmail\":\"not-an-email\",\"amountCents\":0}");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 422);
    assert(find(resp.body, "customer_email") >= 0 && find(resp.body, "amount_cents") >= 0);

    // 4. Valid order creation -> 201 + DB row + queued receipt job
    fill_req(req, "POST", "/v1/orders", op_tok[..], "{\"customerEmail\":\"alice@kense.ai\",\"amountCents\":4900}");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 201);
    var created = OrderView { .. };
    assert(kboot_validation::from_json(resp.body[..], created));
    assert(created.amount_cents == 4900 && created.customer_email[..] == "alice@kense.ai");
    assert(kboot_queue::queue_count_status(db, "default", "pending") == 1);

    // 5. GET /v1/orders/{id} + GET /v1/orders + 404 on unknown ID
    var get_path: u8[>..] = [];
    format(get_path, "/v1/orders/", created.id[..]);
    fill_req(req, "GET", get_path[..], viewer_tok[..], "");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 200 && find(resp.body, "alice@kense.ai") >= 0);

    fill_req(req, "GET", "/v1/orders/ord_missing", viewer_tok[..], "");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 404);

    fill_req(req, "GET", "/v1/orders", viewer_tok[..], "");
    let _ = resp.reset();
    kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role => check_auth(c, r, s, role) }
    assert(resp.status == 200 && find(resp.body, created.id[..]) >= 0);

    // 6. Execute @Job("default", 3) send_receipt via worker
    let ran, jerr = kboot_queue::run_worker_once(db, ctx, "default", kboot_ddd::now_ms(), 30000);
    assert(ran && jerr.is_ok() && ctx.receipts_sent == 1);
    assert(kboot_queue::queue_count_status(db, "default", "completed") == 1);
    print("orders_api integration tests passed\n");
}
