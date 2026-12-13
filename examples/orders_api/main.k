// Orders API — Idiomatic KBoot v0.4.0 Declarative Decorator Reference Service
// Zero manual route tables, zero manual JSON glue, auto-migrated @Table models,
// automatic OpenAPI 3.1.0 (/openapi.json), @Throttle, @RequireRole, @Job & @Scheduled.

import std;
import kboot;
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_queue;

@kboot_ddd::Aggregate("Order", "billing")
@kboot_orm::Table("orders")
struct kboot_models::Order {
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

struct CreateOrderInput {
    @kboot_validation::Required
    @kboot_validation::Email
    @kboot_validation::JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @kboot_validation::Range(1, 100000000)
    @kboot_validation::JsonName("amountCents")
    amount_cents: i64 = 0,
}

struct OrderView {
    id: u8[..63] = "",
    @kboot_validation::JsonName("customerEmail")
    customer_email: u8[..127] = "",
    @kboot_validation::JsonName("amountCents")
    amount_cents: i64 = 0,
    status: u8[..31] = "created",
}

struct AppCtx {
    db: kboot_orm::Db,
    jwt_secret: u8[..127] = "dev-orders-secret",
}

@kboot_http::Get("/v1/orders")
@kboot_http::CacheControl("private, max-age=5")
@kboot_http::OpenApi("List paginated orders", "Orders")
fn kboot_routes::list_orders(ctx: AppCtx&, req: kboot_http::Request&, resp: kboot_http::Response&) {
    let _ = req;
    var page_json: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Order>(ctx.db, "id", false, 1, 20, page_json);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    kboot_http::resp_json(resp, 200, page_json[..]);
}

@kboot_http::Get("/v1/orders/{id}")
@kboot_http::OpenApi("Get order by ID", "Orders")
fn kboot_routes::get_order(ctx: AppCtx&, req: kboot_http::Request&, resp: kboot_http::Response&) {
    let id = kboot_http::req_param(req, "id");
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Order>(ctx.db, id, row);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    if !found { kboot_http::resp_error(resp, kboot_ddd::err_not_found("order", id)); return; }
    kboot_http::resp_json(resp, 200, row[..]);
}

@kboot_http::Post("/v1/orders")
@kboot_http::Throttle(60, 60000)
@kboot_http::OpenApi("Create order", "Orders")
fn kboot_routes::create_order(ctx: AppCtx&, req: kboot_http::Request&, resp: kboot_http::Response&) {
    var input = CreateOrderInput { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: input.customer_email,
        amount_cents: input.amount_cents,
        status: "created",
    };
    let ierr = kboot_orm::insert_model(ctx.db, order);
    if kboot_ddd::is_err(ierr) { kboot_http::resp_error(resp, ierr); return; }

    var jid: u8[>..] = [];
    let _, _ = kboot_queue::enqueue_unique(ctx.db, "default", "send_receipt", "{}", order.id[..], 0, 3, "", jid);
    kboot_http::resp_json_struct(resp, 201, OrderView {
        id: order.id, customer_email: order.customer_email,
        amount_cents: order.amount_cents, status: order.status,
    });
}

@kboot_queue::Job("default", 3)
fn kboot_jobs::send_receipt(db: const kboot_orm::Db&, ctx: AppCtx&,
                            job: kboot_queue::ClaimedJob, payload: const u8[:]) -> kboot_ddd::DomainError {
    let _ = db; let _ = ctx; let _ = job; let _ = payload;
    return kboot_ddd::ok_err();
}

fn check_auth(ctx: AppCtx&, req: kboot_http::Request&, resp: kboot_http::Response&, min_role: const u8[:]) -> bool {
    let _ = min_role;
    let tok = kboot_http::req_bearer(req);
    var claims: u8[>..] = [];
    if tok.len == 0 || !kboot_auth::jwt_verify_hs256(tok, ctx.jwt_secret[..], kboot_ddd::now_sec(), claims) {
        kboot_http::resp_error(resp, kboot_ddd::err_unauthorized("invalid bearer token"));
        return false;
    }
    return true;
}

fn main() {
    var cfg = kboot_config::Config { .. };
    let _ = kboot_config::config_load_dotenv_file(cfg, ".env", false);
    var app = kboot::configure("OrdersAPI", "0.4.0");
    app.db_path = "orders.db";
    kboot::with_config(app, cfg);

    var db, _ = kboot_orm::db_open_sqlite(app.db_path[..]);
    defer kboot_orm::db_close(db);
    let _ = kboot::bootstrap_app(db);

    var ctx = AppCtx { db: db, jwt_secret: app.jwt_secret };
    var rl = kboot_http::RateLimiter { .. };
    var metrics = kboot_config::Metrics { .. };

    let rc = kboot::serve_app(app, db, ctx, rl, metrics, 10000) { c, req, resp, role =>
        check_auth(c, req, resp, role)
    };
    exit(rc);
}
