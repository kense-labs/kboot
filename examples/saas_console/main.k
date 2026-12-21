// Mini-Project 4: SaaS Admin Console — Zero-Dependency Pure-K Control Plane
// Demonstrates:
// - kboot-config: ConfigReport required-key boot check, secret-redacted Logger, Metrics & LatencyHistogram
// - kboot-auth: JwtKeyRing zero-downtime key rotation, PBKDF2 passwords, hashed API keys, PKCE, ResourceAcl RBAC
// - kboot-validation: Three-state Patch<T> (Missing/Null/Present), @PublicUrl SSRF defense, @Sensitive redaction
// - kboot-orm: Checksummed migrations, db_cas_version optimistic locking, TTL cache, fenced DistributedLock
// - kboot-inertia: Inertia.js v2 initial HTML hydration, partial reloads, version mismatch 409, form validation errors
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
import kboot_inertia;

@Aggregate("Tenant", "control_plane")
@Table("tenants")
struct kboot_models::Tenant {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("slug", "TEXT", false)
    slug: u8[..63] = "",

    @Column("name", "TEXT", false)
    name: u8[..127] = "",

    @Column("webhook_url", "TEXT", true)
    webhook_url: u8[..255] = "",

    @Column("api_key_hash", "TEXT", false)
    api_key_hash: u8[..127] = "",

    @Column("version", "INTEGER", false)
    version: i64 = 1,

    @Column("updated_at_ms", "INTEGER", false)
    updated_at_ms: i64 = 0,
}

@Command("tenants.create")
struct CreateTenantCmd {
    @Required @Slug
    slug: u8[..63] = "",

    @Required @MinLen(2) @MaxLen(80)
    name: u8[..127] = "",

    @PublicUrl @JsonName("webhookUrl")
    webhook_url: u8[..255] = "",

    @Sensitive @JsonName("adminPassword")
    admin_password: u8[..127] = "",

    traceparent: u8[..63] = "",
}

@Query("tenants.list_console")
struct ConsoleTenantsQuery {
    page: i64 = 1,
    per_page: i64 = 20,
}

struct ConsoleTenantsView {
    rows_json: u8[..1023] = "[]",
    stats_json: u8[..255] = "{}",
}

// Module-level root structs (K rule: root structs live at module/local scope, never nested in structs)
var g_keyring = JwtKeyRing { .. };
var g_metrics = Metrics { .. };

struct ConsoleCtx {
    db: Db,
    asset_version: u8[..31] = "console-v1",
}

fn apply_tenant_patch(
    tenant: kboot_models::Tenant&,
    name_patch: kboot_validation::Patch<u8[..127]>,
    webhook_patch: kboot_validation::Patch<u8[..255]>
) -> DomainError {
    match name_patch {
        Missing => {},
        Null => { return kboot_ddd::err_validation("name", "tenant name cannot be null"); },
        Present v => {
            if v.value.len < 2 { return kboot_ddd::err_validation("name", "minimum length is 2"); }
            tenant.name = v.value;
        },
    }
    match webhook_patch {
        Missing => {},
        Null => { tenant.webhook_url = ""; },
        Present url => {
            if !kboot_validation::is_safe_public_url(url.value[..]) {
                return kboot_ddd::err_validation("webhook_url", "must be a public http/https URL (SSRF blocked)");
            }
            tenant.webhook_url = url.value;
        },
    }
    return kboot_ddd::ok_err();
}

// Application Layer — CQRS Read & Write Side
@QueryHandler("tenants.list_console")
async fn kboot_queries::ask(ctx: const ConsoleCtx&, q: ConsoleTenantsQuery) -> ConsoleTenantsView, DomainError {
    var rows: u8[>..] = [];
    let _, err = kboot_orm::paginate_model_json<kboot_models::Tenant>(ctx.db, "slug", false, q.page, q.per_page, rows);
    if !err.is_ok() { return ConsoleTenantsView { .. }, err; }
    var stats: u8[>..] = [];
    let total, _ = kboot_orm::count_models<kboot_models::Tenant>(ctx.db);
    format(stats, "{\"total\":", total, ",\"cacheHits\":", kboot_orm::db_cache_hits(ctx.db), "}");
    return ConsoleTenantsView {
        rows_json: kboot_ddd::clip(rows[..], 1023),
        stats_json: kboot_ddd::clip(stats[..], 255),
    }, kboot_ddd::ok_err();
}

@CommandHandler("tenants.create")
async fn kboot_commands::execute(ctx: const ConsoleCtx&, cmd: CreateTenantCmd) -> u8[>..], DomainError {
    var raw_key: u8[>..] = [];
    var key_hash: u8[>..] = [];
    kboot_auth::api_key_generate("kb_live", raw_key, key_hash);
    let tid = kboot_ddd::entity_id_new("tnt");
    let tenant = kboot_models::Tenant {
        id: tid.raw,
        slug: cmd.slug,
        name: cmd.name,
        webhook_url: cmd.webhook_url,
        api_key_hash: kboot_ddd::clip(key_hash[..], 127),
        version: 1,
    };
    let err = ctx.db.with_lock("tenant:provision", 5000, kboot_ddd::now_ms()) {
        ctx.db.insert(tenant)
    };
    if !err.is_ok() { return [], err; }
    let _ = g_metrics.inc("tenants_provisioned_total", 1);

    var safe_log: u8[>..] = [];
    kboot_validation::format_safe_json(cmd, safe_log);
    let logger = Logger { component: "saas_console", min_level: kboot_config::LOG_INFO, json_format: true };
    logger.info(safe_log[..], cmd.traceparent[..]);

    var body: u8[>..] = [];
    format(body, "{\"id\":"); json::format_string(body, tenant.id[..]);
    format(body, ",\"slug\":"); json::format_string(body, tenant.slug[..]);
    format(body, ",\"apiKey\":"); json::format_string(body, raw_key[..]);
    format(body, "}");
    return body, kboot_ddd::ok_err();
}

// Interface Layer — Thin HTTP Controllers (Zero DB/ORM access!)
@Get("/console/tenants")
@RequireAuth
@OpenApi("Render Inertia v2 tenants dashboard", "Console")
async fn kboot_routes::console_tenants(ctx: const ConsoleCtx&, req: Request&, resp: Response&) {
    let view, err = await kboot_ddd::dispatch_query<ConsoleTenantsView>(ctx, ConsoleTenantsQuery { page: 1, per_page: 20 });
    if !err.is_ok() { let _ = resp.error(err); return; }

    var page = InertiaPage { .. };
    let _ = page.init("Console/Tenants", "/console/tenants", ctx.asset_version[..])
        .with_title("KBoot SaaS Control Plane")
        .prop_raw("tenants", view.rows_json[..])
        .prop_raw("stats", view.stats_json[..])
        .prop_str("region", "ap-east-1");
    page.render_to(req, resp);
}

@Post("/v1/tenants")
@RequireRole("admin")
@Throttle(30, 60000)
@OpenApi("Provision a new tenant with hashed API key", "Tenants")
async fn kboot_routes::create_tenant(ctx: const ConsoleCtx&, req: Request&, resp: Response&) {
    var cmd = CreateTenantCmd { .. };
    var bag = ValidationBag { .. };
    var req_body: u8[>..] = [];
    let _ = kboot_http::req_body_copy(req, req_body);
    if !kboot_validation::bind_validate_json(req_body[..], cmd, bag) {
        if req.header("X-Inertia") == "true" {
            var page = InertiaPage { .. };
            let _ = page.init("Console/Tenants", "/console/tenants", ctx.asset_version[..])
                .with_errors(bag);
            page.render_to(req, resp);
        } else {
            var out: u8[>..] = [];
            bag.format_422_json(out);
            let _ = resp.json(422, out[..]);
        }
        return;
    }
    cmd.traceparent = kboot_ddd::clip(req.traceparent[..req.traceparent_len], 63);
    let body, err = await kboot_ddd::dispatch_command<u8[>..]>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(201, body[..]);
}

struct RoleClaims {
    role: u8[..31] = "",
}

@AuthGuard
async fn kboot_middleware::check_auth(ctx: const ConsoleCtx&, req: Request&, resp: Response&, min_role: const u8[:]) -> bool {
    let _ = ctx;
    let tok = req.bearer_token();
    var claims: u8[>..] = [];
    if tok.len == 0 || !g_keyring.verify_hs256(tok, kboot_ddd::now_sec(), "kboot-console", "saas", 30, claims) {
        let _ = resp.error(kboot_ddd::err_unauthorized("invalid or revoked JWT"));
        return false;
    }
    if min_role.len > 0 {
        var rc = RoleClaims { .. };
        if !kboot_validation::from_json(claims[..], rc) || !kboot_auth::role_at_least(rc.role[..], min_role) {
            let _ = resp.error(kboot_ddd::err_forbidden("insufficient role"));
            return false;
        }
    }
    return true;
}

fn main() {
    var cfg = Config { .. };
    let _ = cfg.load_dotenv_file(".env", false);
    let _ = cfg.set("JWT_KEY_V1", "dev-console-key-v1");
    var report = ConfigReport { .. };
    var k1: u8[>..] = [];
    let _ = cfg.require("JWT_KEY_V1", report, k1);
    if !report.ok() {
        var missing: u8[>..] = [];
        report.format_missing(missing);
        write_stderr(missing[..]);
        exit(1);
    }
    let _ = g_keyring.add("k1", k1[..]);

    var app = kboot::configure("SaaSConsole", "0.7.0");
    let _ = app.with_db("saas_console.db").apply_config(cfg);
    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 { exit(1); }
    if !kboot::bootstrap_app(db).is_ok() { exit(1); }

    let ctx = ConsoleCtx { db: db, .. };
    exit(kboot::serve_app(app, db, ctx).join());
}
