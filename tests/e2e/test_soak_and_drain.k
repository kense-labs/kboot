// Sustained Soak, Live Gzip Negotiation, In-Flight Graceful Drain & Lifecycle Hooks E2E
import std;
import net;
import tasks;
import kboot;
import kboot.prelude;
import kboot_auth;
import kboot_config;
import kboot_http;
import kboot_orm;
import kboot_mesh;

struct SoakCtx {
    allow_start: bool = true,
    started_ptr: u64 = 0,
    stopped_ptr: u64 = 0,
    reqs_ptr: u64 = 0,
}

@OnStart("soak.init")
async fn kboot_lifecycle::on_start_soak(ctx: const SoakCtx&) -> bool {
    if !ctx.allow_start { return false; }
    if ctx.started_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.started_ptr, 1); }
    return true;
}

@OnShutdown("soak.cleanup")
async fn kboot_lifecycle::on_stop_soak(ctx: const SoakCtx&) {
    if ctx.stopped_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.stopped_ptr, 1); }
}

struct DiE2ECfg {
    endpoint: u8[..63] = "https://billing.kense.local",
}

struct DiE2EClient {
    endpoint: u8[..63] = "",
    ready: bool = false,
}

@Provide("billing_client")
async fn kboot_providers::make_billing_client(cfg: const DiE2ECfg&) -> DiE2EClient {
    return DiE2EClient { endpoint: cfg.endpoint, ready: true };
}

@Injectable("singleton")
struct kboot_services::DiE2EService {
    @Inject("billing_client") client: DiE2EClient = DiE2EClient { .. },
}

@Timed("soak.aop_op")
@AuditLog("soak.aop_op")
async fn soak_aop_verified_op(v: i64) -> i64 {
    return v * 2;
}

@Get("/v1/soak/ping")
async fn kboot_routes::soak_ping(ctx: const SoakCtx&, req: Request&, resp: Response&) {
    let _ = req;
    if ctx.reqs_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.reqs_ptr, 1); }
    let _ = resp.json(200, "{\"ok\":true}");
}

@Get("/v1/soak/large")
async fn kboot_routes::soak_large(ctx: const SoakCtx&, req: Request&, resp: Response&) {
    let _ = ctx; let _ = req;
    var body: u8[>..] = [];
    body.append("{\"records\":[");
    for i in 0..32 {
        if i > 0 { body.push(','); }
        body.append("{\"id\":\"rec_soak_001\",\"status\":\"active\",\"region\":\"us-east\"}");
    }
    body.append("]}");
    let _ = resp.json(200, body[..]);
}

@Get("/v1/soak/slow-drain")
async fn kboot_routes::soak_slow_drain(ctx: const SoakCtx&, req: Request&, resp: Response&) {
    let _ = ctx; let _ = req;
    let _ = await delay_ms(40);
    let _ = resp.json(200, "{\"drained_cleanly\":true}");
}

async fn soak_server_task(srv: kboot_http::AsyncServerHandle, db: Db, reqs_ptr: u64, target_reqs: i64) -> i64 {
    let app = kboot::configure("SoakSvc", "1.2.0");
    let ctx = SoakCtx { allow_start: true, started_ptr: 0, stopped_ptr: 0, reqs_ptr: reqs_ptr };
    return await kboot::serve_async_loop(srv, app, db, ctx, target_reqs, 50);
}

// 15 persistent Keep-Alive connections x 10 requests each = 150 requests (including gzip negotiation!)
async fn soak_clients_task(port: i32) -> bool {
    for c in 0..15 {
        using var sock = await kboot_http::tcp_socket_connect_async("127.0.0.1", port, 3000);
        if !kboot_http::tcp_socket_valid(sock) { return false; }
        for r in 0..10 {
            let is_last = (r == 9);
            let want_gz = (c == 0 && r == 0);
            var wire: u8[>..] = [];
            if want_gz {
                wire.append("GET /v1/soak/large HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\n\r\n");
            } else if is_last {
                wire.append("GET /v1/soak/ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
            } else {
                wire.append("GET /v1/soak/ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
            }
            if (await net::write_async(sock.fd, wire[..], 3000)) != wire.len { return false; }
            var resp: u8[>..] = [];
            let n = await net::read_async(sock.fd, resp, 8192, 3000);
            if n <= 0 || find(resp[..], "HTTP/1.1 200 OK") < 0 { return false; }
            if want_gz {
                if find(resp[..], "Content-Encoding: gzip") < 0 { return false; }
                let body_off = find(resp[..], "\r\n\r\n");
                if body_off < 0 { return false; }
                var plain: u8[>..] = [];
                if kboot_http::gzip_decompress_safe(resp[body_off + 4..], 65536, plain) <= 0 { return false; }
                if find(plain[..], "rec_soak_001") < 0 { return false; }
            }
            if is_last && find(resp[..], "Connection: close") < 0 { return false; }
        }
    }
    return true;
}

async fn drain_trigger_task(srv: kboot_http::AsyncServerHandle) -> bool {
    let _ = await delay_ms(15);
    kboot_http::async_server_begin_drain(srv);
    return true;
}

async fn drain_inflight_client_task(port: i32) -> bool {
    using var sock = await kboot_http::tcp_socket_connect_async("127.0.0.1", port, 3000);
    if !kboot_http::tcp_socket_valid(sock) { return false; }
    // Client requests HTTP/1.1 Keep-Alive, but server begins draining mid-request -> MUST reply 200 + Connection: close!
    let req = "GET /v1/soak/slow-drain HTTP/1.1\r\nHost: localhost\r\n\r\n";
    if (await net::write_async(sock.fd, req, 3000)) != req.len { return false; }
    var resp: u8[>..] = [];
    let n = await net::read_async(sock.fd, resp, 4096, 3000);
    return n > 0 &&
           find(resp[..], "HTTP/1.1 200 OK") >= 0 &&
           find(resp[..], "\"drained_cleanly\":true") >= 0 &&
           find(resp[..], "Connection: close") >= 0 &&
           find(resp[..], "Connection: keep-alive") < 0;
}

async fn drain_server_and_trigger(srv: kboot_http::AsyncServerHandle, db: kboot_orm::Db) -> i64 {
    let served_d, trig_ok = await tasks::join2(
        soak_server_task(srv, db, 0, 0),
        drain_trigger_task(srv)
    );
    if trig_ok { return served_d; }
    return -1;
}

async fn run_soak_and_drain_e2e() -> bool {
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0 && kboot::bootstrap_app(db).is_ok());

    let counters = ffi::alloc(24);
    assert(counters != 0);
    defer ffi::free(counters);
    ffi::atomic_store_i64(counters + 0, 0);
    ffi::atomic_store_i64(counters + 8, 0);
    ffi::atomic_store_i64(counters + 16, 0);

    // 1. Declarative @OnStart (fail-fast + success) & @OnShutdown lifecycle ordering
    {
        let bad_ctx = SoakCtx { allow_start: false, started_ptr: counters + 0, stopped_ptr: counters + 8, reqs_ptr: 0 };
        assert(!(await kboot::run_startup_hooks(bad_ctx)));
        assert(ffi::atomic_load_i64(counters + 0) == 0);

        let good_ctx = SoakCtx { allow_start: true, started_ptr: counters + 0, stopped_ptr: counters + 8, reqs_ptr: 0 };
        assert(await kboot::run_startup_hooks(good_ctx));
        assert(ffi::atomic_load_i64(counters + 0) == 1);
        await kboot::run_shutdown_hooks(good_ctx);
        assert(ffi::atomic_load_i64(counters + 8) == 1);
    }

    // 2. Sustained 150-request Keep-Alive + live Gzip soak -> 0 leaked active_conns
    {
        using var srv = kboot_http::async_server_open_using("127.0.0.1", 0);
        assert(kboot_http::async_server_valid(srv));
        let port = kboot_http::async_server_port(srv);
        let served, ok = await tasks::join2(
            soak_server_task(srv, db, counters + 16, 150),
            soak_clients_task(port)
        );
        assert(served == 150 && ok && kboot_http::async_server_active_conns(srv) == 0);
        assert(ffi::atomic_load_i64(counters + 16) == 149);
    }

    // 3. In-flight graceful drain proof: Keep-Alive request finishes 200 OK with Connection: close!
    {
        using var srv_d = kboot_http::async_server_open_using("127.0.0.1", 0);
        assert(kboot_http::async_server_valid(srv_d));
        let dport = kboot_http::async_server_port(srv_d);
        let served_d, cli_ok = await tasks::join2(
            drain_server_and_trigger(srv_d, db),
            drain_inflight_client_task(dport)
        );
        assert(served_d == 1 && cli_ok && kboot_http::async_server_active_conns(srv_d) == 0);
    }

    // 4. Bulkhead + Argon2id soak cycles -> 0 leaked permits
    {
        using var bh = kboot_mesh::bulkhead_open(4);
        for _ in 0..64 {
            using var p1 = await kboot_mesh::bulkhead_acquire_async(bh, 100);
            using var p2 = await kboot_mesh::bulkhead_acquire_async(bh, 100);
            assert(kboot_mesh::bulkhead_permit_valid(p1) && kboot_mesh::bulkhead_permit_valid(p2));
        }
        var in_f: i64 = 0; var waits: i64 = 0; var rej: i64 = 0; var cl = false;
        kboot_mesh::bulkhead_stats(bh, in_f, waits, rej, cl);
        assert(in_f == 0 && waits == 0 && !cl);

        var phc: u8[>..] = [];
        assert(kboot_auth::password_hash_argon2id("soak-pw", phc, 128, 1, 1));
        assert(kboot_auth::password_verify_auto("soak-pw", phc[..]) && !kboot_auth::password_needs_rehash(phc[..]));
    }

    return true;
}

async fn run_streaming_and_resilience_e2e() -> bool {
    // 5. RFC 6238 TOTP replay fencing + FeatureFlag progressive rollout + kill-switch
    var raw_sec: u8[>..] = []; var b32_sec: u8[>..] = []; var code0: u8[>..] = [];
    assert(kboot_auth::totp_generate_secret(raw_sec, b32_sec, 20));
    assert(kboot_auth::totp_code(raw_sec[..], 1700000010, code0));
    var last_step: i64 = -1;
    assert(kboot_auth::totp_verify_fenced(raw_sec[..], code0[..], 1700000010, last_step));
    assert(!kboot_auth::totp_verify_fenced(raw_sec[..], code0[..], 1700000015, last_step));

    var flags = kboot_config::FeatureFlagSet { .. };
    assert(kboot_config::flag_set(flags, "streaming.sse", true, 50, "org_canary"));
    assert(kboot_config::flag_is_enabled(flags, "streaming.sse", "org_canary"));
    assert(kboot_config::flag_kill(flags, "streaming.sse", true));
    assert(!kboot_config::flag_is_enabled(flags, "streaming.sse", "org_canary"));

    // 6. Live AsyncSseStream & AsyncChunkedStream end-to-end TCP round-trip
    let ls = net::listen_tcp("127.0.0.1", 0);
    assert(ls > 0);
    defer net::close(ls);
    let lp = net::local_port(ls);
    {
        let cfd = net::connect_tcp("127.0.0.1", lp, 1000);
        let sfd = net::accept(ls, 1000);
        assert(cfd > 0 && sfd > 0);
        defer net::close(cfd);
        {
            using var sse = await kboot_http::sse_begin_async(sfd, "", "", 1000);
            assert(sse.open && (await kboot_http::sse_send_async(sse, "delta", "tok1", "1")));
        }
        net::close(sfd);
        var rx_s: u8[>..] = [];
        while net::read(cfd, rx_s, 1024) > 0 {}
        assert(find(rx_s[..], "id: 1\nevent: delta\ndata: tok1\n\n") >= 0);
    }
    {
        let cfd = net::connect_tcp("127.0.0.1", lp, 1000);
        let sfd = net::accept(ls, 1000);
        assert(cfd > 0 && sfd > 0);
        defer net::close(cfd);
        {
            using var ch = await kboot_http::chunked_begin_async(sfd, 200, "application/x-ndjson", 1000);
            assert(ch.open && (await kboot_http::chunked_write_async(ch, "{\"ok\":1}\n")));
            assert(await kboot_http::chunked_end_async(ch));
        }
        net::close(sfd);
        var rx_c: u8[>..] = [];
        while net::read(cfd, rx_c, 1024) > 0 {}
        let he = find(rx_c[..], "\r\n\r\n");
        var dec: u8[>..] = []; var cons: i64 = 0;
        assert(he > 0 && kboot_http::decode_chunked_consumed(rx_c[he + 4..], dec, cons) && dec[..] == "{\"ok\":1}\n");
    }

    using var tb = kboot_mesh::token_bucket_open(4, 100, 0);
    assert(await kboot_mesh::token_bucket_acquire_async(tb, 4, 50));

    // 8. Bare `@Injectable` + `@Inject` + `@Provide` DI & `@Timed` + `@AuditLog` AOP via `import kboot.prelude;`
    kboot_config::aop_reset_stats();
    assert((await soak_aop_verified_op(21)) == 42);
    assert(kboot_config::aop_timed_count() == 1 && kboot_config::aop_audit_count() == 1);
    let dcfg = DiE2ECfg { .. };
    let dsvc, dok = await kboot_config::di_wire<kboot_services::DiE2EService>(dcfg);
    assert(dok && dsvc.client.ready && dsvc.client.endpoint[..] == "https://billing.kense.local");
    return true;
}

fn run_problem_and_retry_checks() {
    using var prq = kboot_http::make_request("GET", "/v1/orders/missing");
    using var prs = kboot_http::Response { .. };
    let derr = kboot_ddd::err_not_found("order", "missing");
    let _ = kboot_http::resp_problem_domain_error(prs, prq, derr);
    assert(prs.status == 404 && prs.content_type[..prs.content_type_len] == "application/problem+json; charset=utf-8");

    let rp = kboot_mesh::RetryPolicy { max_attempts: 3, base_delay_ms: 20, max_delay_ms: 100 };
    let jms = kboot_mesh::retry_delay_jitter_ms(rp, 1, 77);
    assert(jms >= 0 && jms < 40);
}

fn main() {
    assert(run_soak_and_drain_e2e().join());
    assert(run_streaming_and_resilience_e2e().join());
    run_problem_and_retry_checks();
    print("kboot soak, gzip, in-flight drain & lifecycle E2E passed!");
}
