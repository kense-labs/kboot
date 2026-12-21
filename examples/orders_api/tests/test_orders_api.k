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

@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,
}

@Query("orders.list")
struct ListOrdersQuery {
    page: i64 = 1,
    per_page: i64 = 20,
}

@Query("orders.get")
struct GetOrderQuery {
    id: u8[..63] = "",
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
    receipts_ptr: u64 = 0,
}

@QueryHandler("orders.list")
async fn kboot_queries::ask(ctx: const AppCtx&, q: ListOrdersQuery) -> u8[>..], DomainError {
    var page_json: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Order>(ctx.db, "id", false, q.page, q.per_page, page_json);
    return page_json, err;
}

@QueryHandler("orders.get")
async fn kboot_queries::ask(ctx: const AppCtx&, q: GetOrderQuery) -> u8[>..], DomainError {
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, q.id[..], row);
    if !err.is_ok() { return row, err; }
    if !found { return row, kboot_ddd::err_not_found("order", q.id[..]); }
    return row, kboot_ddd::ok_err();
}

fn enqueue_receipt(db: const Db&, order: const kboot_models::Order&) -> DomainError {
    var pay: u8[>..] = [];
    format(pay, "{\"order_id\":"); json::format_string(pay, order.id[..]);
    format(pay, ",\"amount_cents\":", order.amount_cents, "}");
    var jid: u8[>..] = [];
    let _, qerr = kboot_queue::enqueue_unique(db, "default", "send_receipt", pay[..], order.id[..], 0, 3, "", jid);
    return qerr;
}

@CommandHandler("orders.create")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: CreateOrderCmd) -> OrderView, DomainError {
    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: kboot_ddd::clip(trim(cmd.customer_email[..]), 127),
        amount_cents: cmd.amount_cents,
        status: "created",
    };
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    if !tx.active { return OrderView { .. }, kboot_ddd::err_infra("tx_begin", "failed starting transaction"); }
    let tx_err = tx.db.insert(order).and_then() { enqueue_receipt(tx.db, order) };
    if !tx_err.is_ok() { return OrderView { .. }, tx_err; }
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { return OrderView { .. }, cerr; }
    return OrderView {
        id: order.id, customer_email: order.customer_email,
        amount_cents: order.amount_cents, status: order.status,
    }, kboot_ddd::ok_err();
}

@Get("/v1/orders")
@RequireAuth
@OpenApi("List paginated orders", "Orders")
async fn kboot_routes::list_orders(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let page = req.query_int("page", 1);
    let per_page = req.query_int("per_page", 20);
    let page_json, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, ListOrdersQuery { page: page, per_page: per_page });
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(200, page_json[..]);
}

@Get("/v1/orders/{id}")
@RequireAuth
@OpenApi("Get order by ID", "Orders")
async fn kboot_routes::get_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let row, err = await kboot_ddd::dispatch_query<u8[>..]>(ctx, GetOrderQuery { id: kboot_ddd::clip(req.param("id"), 63) });
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(200, row[..]);
}

@Post("/v1/orders")
@RequireRole("operator")
@Throttle(60, 60000)
@OpenApi("Create order", "Orders")
async fn kboot_routes::create_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let view, err = await kboot_ddd::dispatch_command<OrderView>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, view);
}

@Job("default", 3)
async fn kboot_jobs::send_receipt(db: Db, ctx: const AppCtx&,
                                  job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db; let _ = job_id; let _ = payload;
    if ctx.receipts_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.receipts_ptr, 1); }
    return true;
}

struct RoleClaims {
    role: u8[..31] = "",
}

@AuthGuard
async fn kboot_middleware::check_auth(ctx: const AppCtx&, req: Request&, resp: Response&, min_role: const u8[:]) -> bool {
    let tok = req.bearer_token();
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

fn build_req(method: const u8[:], path: const u8[:], bearer: const u8[:], body: const u8[:]) -> Request {
    var req = kboot_http::make_request(method, path, body);
    if bearer.len > 0 {
        var auth_val: u8[>..] = [];
        format(auth_val, "Bearer ", bearer);
        kboot_http::req_set_header(req, "Authorization", auth_val[..]);
    }
    return req;
}

async fn run_orders_e2e() -> bool {
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0);
    assert(kboot::bootstrap_app(db).is_ok());

    let receipts_ptr = ffi::alloc(8);
    assert(receipts_ptr != 0);
    defer ffi::free(receipts_ptr);
    ffi::atomic_store_i64(receipts_ptr, 0);

    let app = kboot::configure("OrdersAPI", "0.7.0");
    let ctx = AppCtx { db: db, receipts_ptr: receipts_ptr, .. };
    using var rl = kboot_http::throttle_limiter_new();
    using var mh = kboot_http::metrics_handle_new();

    var op_tok: u8[>..] = [];
    kboot_auth::jwt_sign_hs256("{\"sub\":\"u_op\",\"role\":\"operator\",\"exp\":4000000000}", ctx.jwt_secret[..], op_tok);
    var viewer_tok: u8[>..] = [];
    kboot_auth::jwt_sign_hs256("{\"sub\":\"u_vw\",\"role\":\"viewer\",\"exp\":4000000000}", ctx.jwt_secret[..], viewer_tok);

    // 1. Missing token -> 401 Unauthorized
    {
        using var req = build_req("POST", "/v1/orders", "", "{\"customerEmail\":\"a@b.com\",\"amountCents\":100}");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        assert(resp.status == 401);
    }

    // 2. Insufficient role (viewer < operator) -> 403 Forbidden
    {
        using var req = build_req("POST", "/v1/orders", viewer_tok[..], "{\"customerEmail\":\"a@b.com\",\"amountCents\":100}");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        assert(resp.status == 403);
    }

    // 3. Invalid payload -> 422 Unprocessable Entity
    {
        using var req = build_req("POST", "/v1/orders", op_tok[..], "{\"customerEmail\":\"not-an-email\",\"amountCents\":0}");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        assert(resp.status == 422);
        var b: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp, b);
        assert(find(b[..], "customer_email") >= 0 && find(b[..], "amount_cents") >= 0);
    }

    // 4. Valid order creation -> 201 + DB row + queued receipt job
    var created = OrderView { .. };
    {
        using var req = build_req("POST", "/v1/orders", op_tok[..], "{\"customerEmail\":\"alice@kense.ai\",\"amountCents\":4900}");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        assert(resp.status == 201);
        var b: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp, b);
        assert(kboot_validation::from_json(b[..], created));
        assert(created.amount_cents == 4900 && created.customer_email[..] == "alice@kense.ai");
        assert(kboot_queue::queue_count_status(db, "default", "pending") == 1);
    }

    // 5. GET /v1/orders/{id} + GET /v1/orders + 404 on unknown ID
    {
        var get_path: u8[>..] = [];
        format(get_path, "/v1/orders/", created.id[..]);
        using var req = build_req("GET", get_path[..], viewer_tok[..], "");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        var b: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp, b);
        assert(resp.status == 200 && find(b[..], "alice@kense.ai") >= 0);
    }
    {
        using var req = build_req("GET", "/v1/orders/ord_missing", viewer_tok[..], "");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        assert(resp.status == 404);
    }
    {
        using var req = build_req("GET", "/v1/orders", viewer_tok[..], "");
        using var resp = Response { .. };
        await kboot::handle_app_request(app, db, ctx, rl, mh, req, resp);
        var b: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp, b);
        assert(resp.status == 200 && find(b[..], created.id[..]) >= 0);
    }

    // 6. Execute async @Job("default", 3) send_receipt via worker
    assert(await kboot_queue::run_worker_once(db, ctx, "default", kboot_ddd::now_ms(), 30000));
    assert(ffi::atomic_load_i64(receipts_ptr) == 1);
    assert(kboot_queue::queue_count_status(db, "default", "completed") == 1);
    return true;
}

fn main() {
    assert(run_orders_e2e().join());
    print("orders_api async-first integration tests passed\n");
}
