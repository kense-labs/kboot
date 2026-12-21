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
import kboot_realtime;
import kboot_queue;
import kboot_workflow;
import kboot_inertia;

// Full-stack E2E test proving ALL 11 sub-packages compose seamlessly inside one KBoot DDD app!

@kboot_ddd::Aggregate("Project", "kspace")
@kboot_orm::Table("projects")
struct Project {
    @kboot_orm::PrimaryKey
    @kboot_orm::Column("id", "TEXT", false)
    id: u8[..63] = "",

    @kboot_orm::Column("slug", "TEXT UNIQUE", false)
    @kboot_validation::Required
    @kboot_validation::Slug
    slug: u8[..63] = "",

    @kboot_orm::Column("name", "TEXT", false)
    @kboot_validation::Required
    @kboot_validation::MinLen(2)
    name: u8[..127] = "",
}

fn main() {
    var cfg = kboot_config::Config { .. };
    let _ = cfg.load_dotenv("JWT_SECRET=kboot-test-secret\nCORS_ORIGINS=*\n", true);
    var app = kboot::configure("KSpace-E2E", "1.0.0");
    let _ = app
        .with_host("127.0.0.1")
        .with_port(8080)
        .with_db(":memory:")
        .with_cors("https://kense.ai")
        .with_jwt_secret("override-me")
        .with_workers(4)
        .with_keepalive(true, 4000, 100)
        .with_trust_proxy(true)
        .apply_config(cfg);
    assert(app.host[..] == "127.0.0.1" && app.port == 8080 && app.workers == 4);
    assert(app.keepalive_enabled && app.keepalive_timeout_ms == 4000 && app.keepalive_max_requests == 100);
    assert(app.trust_proxy && app.jwt_secret[..] == "kboot-test-secret" && app.cors_origins[..] == "*");

    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot::bootstrap_storage(db)));

    // Run schema migration derived at compile time from @Table / @Column!
    var ddl: u8[>..] = [];
    kboot_orm::create_table_sql<Project>(ddl);
    let applied, em = kboot_orm::run_migration(db, "001", "create_projects", ddl[..]);
    assert(!kboot_ddd::is_err(em) && applied);

    // Mint JWT for authenticated request
    var jwt: u8[>..] = [];
    kboot_auth::jwt_sign_hs256("{\"sub\":\"u_1\",\"email\":\"roy@kense.ai\",\"exp\":4000000000}", app.jwt_secret[..], jwt);

    var hub = kboot_realtime::WakeHub { .. };
    let listener = net::listen_tcp("127.0.0.1", 0);
    assert(listener > 0);
    defer net::close(listener);
    let port = net::local_port(listener);
    let scfg = kboot::server_config(app);

    // RequestSync 1: GET /ready
    let c1 = net::connect_tcp("127.0.0.1", port, 1000);
    let p1 = net::accept(listener, 1000);
    assert(net::write_all(c1, "GET /ready HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    kboot_http::serve_one(p1, scfg) { req, resp =>
        if kboot_http::match_route("GET", "/ready", req) {
            kboot::handle_ready(db, resp);
        }
    }
    net::close(p1);
    var raw1: u8[>..] = [];
    loop { let n = net::read(c1, raw1, 4096); if n <= 0 { break; } }
    net::close(c1);
    assert(find(raw1, "\"database\":\"ok\"") >= 0);

    // RequestSync 2: POST /v1/projects (JWT Auth + @Validation + SQLite + DDD Outbox + Queue + WakeHub!)
    let c2 = net::connect_tcp("127.0.0.1", port, 1000);
    let p2 = net::accept(listener, 1000);
    var req_wire: u8[>..] = [];
    let body2 = "{\"slug\":\"kense-os\",\"name\":\"Kense OS\"}";
    format(req_wire,
        "POST /v1/projects HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer ", jwt[..],
        "\r\nContent-Type: application/json\r\nContent-Length: ", body2.len, "\r\n\r\n", body2);
    assert(net::write_all(c2, req_wire[..]));
    kboot_http::serve_one(p2, scfg) { req, resp =>
        if kboot_http::match_route("POST", "/v1/projects", req) {
            let tok = kboot_http::req_bearer(req);
            var claims: u8[>..] = [];
            if !kboot_auth::jwt_verify_hs256(tok, app.jwt_secret[..], kboot_ddd::now_sec(), claims) {
                kboot_http::resp_error(resp, kboot_ddd::err_unauthorized("invalid jwt"));
                return;
            }
            var slug_s: u8[>..] = [];
            var name_s: u8[>..] = [];
            var r = json::reader(req.body[..]);
            var sc: u8[>..] = [];
            json::each_member(r) { k =>
                if k == "slug" { slug_s.append(json::read_string(r, sc)); }
                else if k == "name" { name_s.append(json::read_string(r, sc)); }
                else { json::skip(r); }
            }
            let pid = kboot_ddd::entity_id_new("prj");
            let proj = Project { id: pid.raw, slug: kboot_ddd::clip(slug_s[..], 63), name: kboot_ddd::clip(name_s[..], 127) };
            var bag = kboot_validation::ValidationBag { .. };
            if !kboot_validation::validate(proj, bag) {
                var e422: u8[>..] = [];
                kboot_validation::bag_format_422_json(bag, e422);
                kboot_http::resp_json(resp, 422, e422[..]);
                return;
            }
            let _ = kboot_orm::db_begin(db);
            let ins, _ = kboot_orm::db_prepare(db, "INSERT INTO projects (id, slug, name) VALUES (?, ?, ?)");
            let _ = kboot_orm::sqlite_bind_text(ins, 1, proj.id[..]);
            let _ = kboot_orm::sqlite_bind_text(ins, 2, proj.slug[..]);
            let _ = kboot_orm::sqlite_bind_text(ins, 3, proj.name[..]);
            let _ = kboot_orm::sqlite_step(ins);
            kboot_orm::sqlite_finalize(ins);

            var uow = kboot_ddd::UnitOfWork { .. };
            var evts = kboot_ddd::EventCollector { .. };
            let _ = kboot_ddd::uow_begin(uow);
            let meta = kboot_ddd::aggregate_reconstitute(proj.id[..], 1, kboot_ddd::now_ms(), kboot_ddd::now_ms(), 0);
            let corr = kboot_ddd::correlation_new("human", "roy@kense.ai", proj.id[..]);
            let _ = kboot_ddd::collector_record(evts, "project.created", "Project", meta, corr, req.body[..]);
            let _ = kboot_ddd::uow_stage_events(uow, evts);
            let _, _ = kboot_orm::flush_uow_outbox(db, uow);
            let _ = kboot_orm::db_commit(db);
            let _ = kboot_ddd::uow_commit(uow);

            var jid: u8[>..] = [];
            let _ = kboot_queue::enqueue(db, "default", "project_provision", req.body[..], 0, 3, "", jid);
            let _ = kboot_realtime::hub_publish_ui_wake(hub, proj.id[..], "projects");

            var out: u8[>..] = [];
            format(out, "{\"id\":\"", proj.id[..], "\",\"slug\":\"", proj.slug[..], "\"}");
            kboot_http::resp_json(resp, 201, out[..]);
        }
    }
    net::close(p2);
    var raw2: u8[>..] = [];
    loop { let n = net::read(c2, raw2, 4096); if n <= 0 { break; } }
    net::close(c2);
    assert(find(raw2, "HTTP/1.1 201 Created") >= 0);
    assert(find(raw2, "\"slug\":\"kense-os\"") >= 0);

    // RequestSync 3: Inertia page response over HTTP
    let c3 = net::connect_tcp("127.0.0.1", port, 1000);
    let p3 = net::accept(listener, 1000);
    assert(net::write_all(c3, "GET /dashboard HTTP/1.1\r\nHost: localhost\r\nX-Inertia: true\r\nX-Inertia-Version: 1\r\n\r\n"));
    kboot_http::serve_one(p3, scfg) { req, resp =>
        if kboot_http::match_route("GET", "/dashboard", req) {
            var page = kboot_inertia::InertiaPage { .. };
            page.init("Dashboard/Index", "/dashboard", "1")
                .prop_str("brand", "KSpace by Kense")
                .render_to(req, resp);
        }
    }
    net::close(p3);
    var raw3: u8[>..] = [];
    loop { let n = net::read(c3, raw3, 4096); if n <= 0 { break; } }
    net::close(c3);
    assert(find(raw3, "X-Inertia: true") >= 0);
    assert(find(raw3, "KSpace by Kense") >= 0);

    // Verify durable workflow + queue claim on the same DB
    var wfid: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_workflow::wf_start(db, "onboard", "kense-os", "{}", wfid)));
    var j = kboot_queue::ClaimedJob { .. };
    var jp: u8[>..] = [];
    let got_j, _ = kboot_queue::claim_next(db, "default", kboot_ddd::now_ms() + 1000, j, jp);
    assert(got_j && j.job_name[..] == "project_provision");

    // Pass-5 regression: compact_partial_arena repacks live partial slices without losing data
    var cfds: i64[256] = [-1; 256];
    var coff: i64[256] = [0; 256];
    var clen: i64[256] = [0; 256];
    var carena: u8[>..] = [];
    carena.append("DEAD____alphaDEAD____beta");
    cfds[1] = 10; coff[1] = 8; clen[1] = 5;
    cfds[2] = 11; coff[2] = 21; clen[2] = 4;
    kboot::compact_partial_arena(cfds, coff, clen, carena);
    assert(carena[..] == "alphabeta" && coff[1] == 0 && coff[2] == 5);

    print("kboot full-stack integration test passed");
}
