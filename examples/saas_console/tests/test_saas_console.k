// Integration test for Mini-Project 4: SaaS Admin Console
// Verifies ConfigReport, Logger secret redaction, Prometheus Metrics + LatencyHistogram,
// JwtKeyRing zero-downtime rotation & revocation, PBKDF2 passwords, hashed API keys, PKCE,
// RBAC/ACL authorize(), three-state Patch<T>, @PublicUrl SSRF blocking, @Sensitive redaction,
// checksummed migrations, db_cas_version optimistic locking, TTL cache, DistributedLock, and Inertia v2!
import std;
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

    @Column("version", "INTEGER", false)
    version: i64 = 1,

    @Column("updated_at_ms", "INTEGER", false)
    updated_at_ms: i64 = 0,
}

struct CreateTenantInput {
    @Required @Slug
    slug: u8[..63] = "",

    @Required @MinLen(2)
    name: u8[..127] = "",

    @PublicUrl
    webhook_url: u8[..255] = "",

    @Sensitive
    api_secret: u8[..127] = "",
}

fn apply_patch(
    t: kboot_models::Tenant&,
    name_p: kboot_validation::Patch<u8[..127]>,
    hook_p: kboot_validation::Patch<u8[..255]>
) -> DomainError {
    match name_p {
        Missing => {},
        Null => { return kboot_ddd::err_validation("name", "cannot be null"); },
        Present v => { t.name = v.value; },
    }
    match hook_p {
        Missing => {},
        Null => { t.webhook_url = ""; },
        Present u => {
            if !kboot_validation::is_safe_public_url(u.value[..]) {
                return kboot_ddd::err_validation("webhook_url", "SSRF blocked");
            }
            t.webhook_url = u.value;
        },
    }
    return kboot_ddd::ok_err();
}

fn main() {
    // 1. ConfigReport required-key check + secret redaction + Prometheus Metrics
    var cfg = Config { .. };
    let _ = cfg.load_dotenv("APP_ENV=prod\nJWT_KEY=super-secret-value\n", true);
    var rep = ConfigReport { .. };
    var jwt_k: u8[>..] = [];
    var missing_k: u8[>..] = [];
    assert(cfg.require("JWT_KEY", rep, jwt_k));
    assert(!cfg.require("STRIPE_SECRET", rep, missing_k));
    assert(!rep.ok());
    var miss_msg: u8[>..] = [];
    rep.format_missing(miss_msg);
    assert(find(miss_msg, "STRIPE_SECRET") >= 0);

    var redacted: u8[>..] = [];
    kboot_config::redact_secrets("Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig key=sk-live_secret99 ghp_token12345", redacted);
    assert(find(redacted, "sk-live_secret99") < 0 && find(redacted, "ghp_token12345") < 0 && find(redacted, "eyJhbGciOi") < 0);

    var metrics = Metrics { .. };
    let _ = metrics.inc("tenants_created", 2).set("active_tenants", 2);
    var prom: u8[>..] = [];
    metrics.render_prometheus(prom);
    assert(find(prom, "tenants_created 2") >= 0);
    var hist = kboot_config::LatencyHistogram { .. };
    let _ = hist.observe_us(420).observe_us(1500);
    var hprom: u8[>..] = [];
    hist.render_prometheus("console_req_us", hprom);
    assert(find(hprom, "console_req_us_count 2") >= 0);

    // 2. JwtKeyRing zero-downtime rotation + PBKDF2 + API Key + PKCE + RBAC/ACL
    var ring = JwtKeyRing { .. };
    let _ = ring.add("k1", "secret-v1-alpha").add("k2", "secret-v2-beta");
    var tok1: u8[>..] = [];
    var tok2: u8[>..] = [];
    assert(kboot_auth::jwt_sign_hs256_kid("{\"sub\":\"u1\",\"iss\":\"kboot\",\"aud\":\"saas\",\"exp\":4000000000}", "k1", "secret-v1-alpha", tok1));
    assert(kboot_auth::jwt_sign_hs256_kid("{\"sub\":\"u1\",\"iss\":\"kboot\",\"aud\":\"saas\",\"exp\":4000000000}", "k2", "secret-v2-beta", tok2));
    var claims: u8[>..] = [];
    assert(ring.verify_hs256(tok1[..], 1700000000, "kboot", "saas", 10, claims));
    assert(ring.verify_hs256(tok2[..], 1700000000, "kboot", "saas", 10, claims));
    let _ = ring.revoke("k1");
    assert(!ring.verify_hs256(tok1[..], 1700000000, "kboot", "saas", 10, claims));
    assert(ring.verify_hs256(tok2[..], 1700000000, "kboot", "saas", 10, claims));

    var phash: u8[>..] = [];
    kboot_auth::password_hash("CorrectHorseBatteryStaple!", 1000, phash);
    assert(kboot_auth::password_verify("CorrectHorseBatteryStaple!", phash[..]));
    assert(!kboot_auth::password_verify("wrong-pass", phash[..]));

    var raw_key: u8[>..] = [];
    var key_hash: u8[>..] = [];
    kboot_auth::api_key_generate("kb_live", raw_key, key_hash);
    assert(kboot_auth::api_key_verify(raw_key[..], key_hash[..]));

    var challenge: u8[>..] = [];
    kboot_auth::pkce_s256_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", challenge);
    assert(kboot_auth::oauth_verify_pkce_exchange("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", challenge[..], "S256"));

    let p = Principal { kind: kboot_auth::PrincipalKind.Human, email: "bob@acme.io", workspace_id: "ws_1", role: "member", .. };
    let res = ResourceAcl { owner_kind: "human", owner_id: "alice@acme.io", owner_email: "alice@acme.io", workspace_id: "ws_1", visibility: "private" };
    var grants: GrantEntry[1] = [GrantEntry { grantee_kind: "human", grantee_id: "bob@acme.io", can_read: true, can_act: false, can_share: false }];
    assert(p.can_read(res, grants[..]));
    assert(!p.can_admin(res, grants[..]));
    assert(p.authorize(res, grants[..], kboot_auth::Right.Admin).http_status() == 403);

    // 3. @PublicUrl SSRF defense + @Sensitive redaction + three-state Patch<T>
    var ssrf_in = CreateTenantInput { slug: "acme", name: "Acme", webhook_url: "http://169.254.169.254/latest/meta-data/", api_secret: "sk_live_999" };
    var bag = ValidationBag { .. };
    assert(!kboot_validation::validate(ssrf_in, bag));
    var safe_out: u8[>..] = [];
    kboot_validation::format_safe_json(ssrf_in, safe_out);
    assert(find(safe_out, "[REDACTED]") >= 0 && find(safe_out, "sk_live_999") < 0);

    // 4. ORM: checksummed migration + CAS optimistic lock + TTL cache + DistributedLock
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0);
    assert(kboot::bootstrap_app(db).is_ok());

    let applied, em = kboot_orm::run_migration_checked(db, "001", "add_audit_log", "CREATE TABLE IF NOT EXISTS tenant_audit(id TEXT PRIMARY KEY);", "sha256:v1");
    assert(applied && em.is_ok());
    let _, em_tamper = kboot_orm::run_migration_checked(db, "001", "add_audit_log", "CREATE TABLE IF NOT EXISTS tenant_audit(id TEXT PRIMARY KEY);", "sha256:tampered");
    assert(!em_tamper.is_ok());

    var meta = kboot_ddd::aggregate_create("tnt");
    var tenant = kboot_models::Tenant { id: meta.id, slug: "acme", name: "Acme Corp", webhook_url: "https://hooks.acme.example/events", version: meta.version, updated_at_ms: meta.updated_at_ms };
    assert(db.insert(tenant).is_ok());
    let _ = meta.mark_persisted();

    // Patch: keep name (Missing), clear webhook (Null)
    var p_miss: kboot_validation::Patch<u8[..127]> = kboot_validation::Patch<u8[..127]>.Missing;
    var p_null: kboot_validation::Patch<u8[..255]> = kboot_validation::Patch<u8[..255]>.Null;
    assert(apply_patch(tenant, p_miss, p_null).is_ok());
    assert(tenant.name[..] == "Acme Corp" && tenant.webhook_url.len == 0);

    // Optimistic CAS lock: touch() bumps version 1 -> 2, CAS succeeds; stale copy fails with 409
    var stale_meta = meta;
    let _ = meta.touch();
    assert(kboot_orm::db_cas_version(db, "tenants", meta).is_ok());
    assert(meta.version == 2 && meta.loaded_version == 2);
    let _ = stale_meta.touch();
    let cas_err = kboot_orm::db_cas_version(db, "tenants", stale_meta);
    assert(!cas_err.is_ok() && cas_err.http_status() == 409);

    // TTL cache + fenced lock
    assert(kboot_orm::cache_put(db, "tenant:acme:plan", "enterprise", 60000, 1000).is_ok());
    var plan_val: u8[>..] = [];
    assert(kboot_orm::cache_get(db, "tenant:acme:plan", 5000, plan_val) && plan_val[..] == "enterprise");
    assert(!kboot_orm::cache_get(db, "tenant:acme:plan", 65000, plan_val));

    let lock_err = db.with_lock("billing:reconcile", 5000, 1000) { kboot_ddd::ok_err() };
    assert(lock_err.is_ok());

    // 5. Inertia.js v2: initial HTML shell vs partial JSON reload vs version 409
    var page = InertiaPage { .. };
    let _ = page.init("Console/Tenants", "/console/tenants", "console-v1")
        .with_title("Control Plane")
        .prop_str("region", "ap-east-1")
        .prop_int("total", 1)
        .with_errors(bag);

    using var req_html = kboot_http::make_request("GET", "/console/tenants");
    using var resp_html = Response { .. };
    page.render_to(req_html, resp_html);
    var hb: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp_html, hb);
    assert(resp_html.status == 200 && find(hb[..], "data-page=") >= 0);

    using var req_part = kboot_http::make_request("GET", "/console/tenants");
    kboot_http::req_set_header(req_part, "X-Inertia", "true");
    kboot_http::req_set_header(req_part, "X-Inertia-Version", "console-v1");
    kboot_http::req_set_header(req_part, "X-Inertia-Partial-Component", "Console/Tenants");
    kboot_http::req_set_header(req_part, "X-Inertia-Partial-Data", "total");
    using var resp_part = Response { .. };
    page.render_to(req_part, resp_part);
    var pb: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp_part, pb);
    assert(resp_part.status == 200 && find(pb[..], "\"total\":1") >= 0 && find(pb[..], "ap-east-1") < 0);

    using var req_stale = kboot_http::make_request("GET", "/console/tenants");
    kboot_http::req_set_header(req_stale, "X-Inertia", "true");
    kboot_http::req_set_header(req_stale, "X-Inertia-Version", "old-v0");
    using var resp_stale = Response { .. };
    page.render_to(req_stale, resp_stale);
    assert(resp_stale.status == 409);

    print("saas_console full-stack integration tests passed\n");
}
