// Orders API — Idiomatic KBoot Declarative & Fluent Functional Reference Service
// One line `import kboot.prelude;` unlocks bare @Get/@Post/@Table/@Required/@Throttle/@OpenApi/@Job!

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
    jwt_secret: u8[..127] = "dev-orders-secret",
}

// ---------------------------------------------------------------------------
// Application Layer — CQRS Read Side (`namespace kboot_queries`)
// ---------------------------------------------------------------------------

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

// ---------------------------------------------------------------------------
// Application Layer — CQRS Write Side (`namespace kboot_commands`)
// ---------------------------------------------------------------------------

fn enqueue_receipt_job(db: const Db&, order: const kboot_models::Order&) -> DomainError {
    var job_pay: u8[>..] = [];
    format(job_pay, "{\"order_id\":"); json::format_string(job_pay, order.id[..]);
    format(job_pay, ",\"amount_cents\":", order.amount_cents, "}");
    var jid: u8[>..] = [];
    let _, qerr = kboot_queue::enqueue_unique(db, "default", "send_receipt", job_pay[..], order.id[..], 0, 3, "", jid);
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
    let tx_err = tx.db.insert(order).and_then() { enqueue_receipt_job(tx.db, order) };
    if !tx_err.is_ok() { return OrderView { .. }, tx_err; } // `using` auto-rolls back!
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { return OrderView { .. }, cerr; }
    return OrderView {
        id: order.id, customer_email: order.customer_email,
        amount_cents: order.amount_cents, status: order.status,
    }, kboot_ddd::ok_err();
}

// ---------------------------------------------------------------------------
// Interface Layer — Thin HTTP Controllers (Zero DB/ORM access!)
// ---------------------------------------------------------------------------

@Get("/v1/orders")
@RequireAuth
@CacheControl("private, max-age=5")
@OpenApi("List paginated orders", "Orders")
async fn kboot_routes::list_orders(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let raw_page = req.query_int("page", 1);
    let page = if raw_page > 0 { raw_page } else { 1 };
    let raw_per = req.query_int("per_page", 20);
    let per_page = if raw_per <= 0 { 20 } else if raw_per > 100 { 100 } else { raw_per };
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
    let _ = db; let _ = ctx; let _ = job_id; let _ = payload;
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

fn main() {
    var cfg = kboot_config::Config { .. };
    let _ = cfg.load_dotenv_file(".env", false);
    var app = kboot::configure("OrdersAPI", "0.7.0");
    let _ = app.with_db("orders.db").apply_config(cfg);

    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 {
        write_stderr("orders_api: failed opening SQLite database\n");
        exit(1);
    }
    let eboot = kboot::bootstrap_app(db);
    if !eboot.is_ok() {
        write_stderr("orders_api: failed bootstrapping framework tables\n");
        exit(1);
    }

    var ctx = AppCtx { db: db, .. };
    if app.jwt_secret.len > 0 { ctx.jwt_secret = app.jwt_secret; }
    exit(kboot::serve_app(app, db, ctx).join());
}
