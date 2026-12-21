// Compile-Time Async-First Route Discovery (`@AsyncGet` / `@AsyncPost`) + `using` Guard E2E Unit Test
import std;
import net;
import tasks;
import kboot from "..";
import kboot.prelude;
import kboot_http;
import kboot_orm;
import kboot_queue;
import kboot_workflow;

struct AsyncTestCtx {
    hits_ptr: u64 = 0,
    upstream_ok: bool = true,
}

@HealthCheck("upstream")
async fn kboot_health::check_upstream(ctx: const AsyncTestCtx&) -> bool {
    return ctx.upstream_ok;
}

@Get("/v1/async-items/:id")
async fn kboot_routes::get_async_item(ctx: const AsyncTestCtx&, req: Request&, resp: Response&) {
    await yield_now();
    let h = ffi::atomic_add_i64(ctx.hits_ptr, 1) + 1;
    var out: u8[>..] = [];
    format(out, "{\"id\":\"", req.param0[..req.param0_len], "\",\"hits\":", h, "}");
    kboot_http::async_resp_json(resp, 200, out[..]);
}

@Post("/v1/async-echo")
async fn kboot_routes::post_async_echo(ctx: const AsyncTestCtx&, req: Request&, resp: Response&) {
    await yield_now();
    let _ = ffi::atomic_add_i64(ctx.hits_ptr, 1);
    var out: u8[>..] = [];
    format(out, "{\"echo\":", if req.body_len > 0 { req.body[..req.body_len] } else { "\"\"" }, "}");
    kboot_http::async_resp_json(resp, 201, out[..]);
}

@Job("async_q", 3)
async fn kboot_jobs::fast_async_job(db: Db, ctx: const AsyncTestCtx&, job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db; let _ = job_id; let _ = payload;
    await yield_now();
    let _ = ffi::atomic_add_i64(ctx.hits_ptr, 1);
    return true;
}

@Job("async_q", 3)
async fn kboot_jobs::slow_cancel_job(db: Db, ctx: const AsyncTestCtx&, job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db; let _ = ctx; let _ = job_id; let _ = payload;
    let _ = await delay_ms(5000);
    return true;
}

@WorkflowDef("async_order", 1)
async fn kboot_workflows::async_order_wf(db: Db, ctx: const AsyncTestCtx&, wf_id: const u8[:]) -> bool {
    var sig: u8[>..] = [];
    let got = await kboot_workflow::wf_wait_signal_async(db, wf_id, "paid", 10, 2000, sig);
    if !got { return false; }
    let _ = ffi::atomic_add_i64(ctx.hits_ptr, 10);
    return true;
}

async fn run_async_server_loop_task(srv: kboot_http::AsyncServerHandle, db: Db, hits_ptr: u64) -> i64 {
    var ctx = AsyncTestCtx { hits_ptr: hits_ptr };
    let app = kboot::configure("AsyncApp", "1.0.0");
    return await kboot::serve_async_loop(srv, app, db, ctx, 3, 50);
}

async fn run_keepalive_single_socket_client(port: i32) -> bool {
    using var sock = await kboot_http::tcp_socket_connect_async("127.0.0.1", port, 3000);
    if !kboot_http::tcp_socket_valid(sock) { return false; }
    // Send 3 HTTP/1.1 requests over the SAME TCP socket (first 2 keep-alive, 3rd close)
    let r1 = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n";
    if (await net::write_async(sock.fd, r1, 3000)) != r1.len { return false; }
    var b1: u8[>..] = [];
    let n1 = await net::read_async(sock.fd, b1, 4096, 3000);
    if n1 <= 0 || find(b1[..], "Connection: keep-alive") < 0 || find(b1[..], "\"runtime\":\"async\"") < 0 { return false; }

    let r2 = "GET /v1/async-items/ka_1 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    if (await net::write_async(sock.fd, r2, 3000)) != r2.len { return false; }
    var b2: u8[>..] = [];
    let n2 = await net::read_async(sock.fd, b2, 4096, 3000);
    if n2 <= 0 || find(b2[..], "Connection: keep-alive") < 0 || find(b2[..], "\"id\":\"ka_1\"") < 0 { return false; }

    let r3 = "GET /v1/async-items/ka_2 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    if (await net::write_async(sock.fd, r3, 3000)) != r3.len { return false; }
    var b3: u8[>..] = [];
    let n3 = await net::read_async(sock.fd, b3, 4096, 3000);
    if n3 <= 0 || find(b3[..], "Connection: close") < 0 || find(b3[..], "\"id\":\"ka_2\"") < 0 { return false; }
    return true;
}

async fn run_async_server_clients_task(port: i32) -> bool {
    var ok_h = false;
    {
        let r_h = await kboot_http::client_call_async(kboot_http::async_http_call("127.0.0.1", port, "GET", "/health", "", "", "", 3000));
        ok_h = r_h.status == 200 && find(r_h.body[..r_h.body_len], "\"runtime\":\"async\"") >= 0;
    }
    var ok_r = false;
    {
        let r_r = await kboot_http::client_call_async(kboot_http::async_http_call("127.0.0.1", port, "GET", "/ready", "", "", "", 3000));
        ok_r = r_r.status == 200 && find(r_r.body[..r_r.body_len], "\"database\":\"ok\"") >= 0;
    }
    var ok_i = false;
    {
        let r_i = await kboot_http::client_call_async(kboot_http::async_http_call("127.0.0.1", port, "GET", "/v1/async-items/srv_1", "", "", "", 3000));
        ok_i = r_i.status == 200 && find(r_i.body[..r_i.body_len], "\"id\":\"srv_1\"") >= 0;
    }
    return ok_h && ok_r && ok_i;
}

async fn run_slow_job_once(db: Db, hits_ptr: u64) -> bool {
    var ctx = AsyncTestCtx { hits_ptr: hits_ptr };
    return await kboot_queue::run_worker_once(db, ctx, "async_q", kboot_ddd::now_ms(), 30000);
}

async fn run_wf_waiter(db: Db, hits_ptr: u64, wf_id_ptr: u64, wf_id_len: i64) -> bool {
    var ctx = AsyncTestCtx { hits_ptr: hits_ptr };
    var wfid: u8[>..] = [];
    let _ = ffi::bytes(wf_id_ptr, wf_id_len, wfid);
    return await kboot_workflow::dispatch_workflow(db, ctx, wfid[..]);
}

async fn deliver_signal_delayed(db: Db, wf_id_ptr: u64, wf_id_len: i64) -> bool {
    let _ = await delay_ms(30);
    var wfid: u8[>..] = [];
    let _ = ffi::bytes(wf_id_ptr, wf_id_len, wfid);
    return kboot_workflow::wf_deliver_signal(db, wfid[..], "paid", "{\"ok\":true}").is_ok();
}

async fn accept_and_serve_routes(lfd: i64, hits_ptr: u64) -> bool {
    var ctx = AsyncTestCtx { hits_ptr: hits_ptr };
    let peer = await net::accept_async(lfd, 3000);
    return await kboot_http::serve_async_routes_once(ctx, peer, 3000);
}

async fn run_async_routes_e2e() -> bool {
    let lfd = net::listen_tcp("127.0.0.1", 0);
    if lfd <= 0 { return false; }
    using var listener = kboot_http::tcp_socket_wrap(lfd);
    let port = net::local_port(listener.fd);

    let hits_ptr = ffi::alloc(8);
    assert(hits_ptr != 0);
    defer ffi::free(hits_ptr);
    ffi::atomic_store_i64(hits_ptr, 0);

    // 1. Live concurrent server + client via `tasks::join2` for @Get("/v1/async-items/:id")
    let c1 = kboot_http::async_http_call("127.0.0.1", port, "GET", "/v1/async-items/item_99", "", "", "", 3000);
    let ok1, r1 = await tasks::join2(
        accept_and_serve_routes(listener.fd, hits_ptr),
        kboot_http::client_call_async(c1)
    );
    assert(ok1 && r1.status == 200);
    assert(find(r1.body[..r1.body_len], "\"id\":\"item_99\"") >= 0 && find(r1.body[..r1.body_len], "\"hits\":1") >= 0);

    // 2. Live concurrent server + client via `tasks::join2` for @Post("/v1/async-echo")
    let c2 = kboot_http::async_http_call("127.0.0.1", port, "POST", "/v1/async-echo", "application/json", "", "{\"msg\":\"hello\"}", 3000);
    let ok2, r2 = await tasks::join2(
        accept_and_serve_routes(listener.fd, hits_ptr),
        kboot_http::client_call_async(c2)
    );
    assert(ok2 && r2.status == 201);
    assert(find(r2.body[..r2.body_len], "\"msg\":\"hello\"") >= 0);
    assert(ffi::atomic_load_i64(hits_ptr) == 2);

    // 3. Unmatched async route -> automatic 404
    let c3 = kboot_http::async_http_call("127.0.0.1", port, "GET", "/v1/nope", "", "", "", 3000);
    let ok3, r3 = await tasks::join2(
        accept_and_serve_routes(listener.fd, hits_ptr),
        kboot_http::client_call_async(c3)
    );
    assert(ok3 && r3.status == 404);

    // 4. Full `kboot::serve_async_loop` + `using var srv = async_server_open_using(...)` + /health & /ready + graceful drain!
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0 && kboot::bootstrap_app(db).is_ok());
    {
        using var srv = kboot_http::async_server_open_using("127.0.0.1", 0);
        assert(kboot_http::async_server_valid(srv));
        let sport = kboot_http::async_server_port(srv);
        let served, cli_ok = await tasks::join2(
            run_async_server_loop_task(srv, db, hits_ptr),
            run_async_server_clients_task(sport)
        );
        assert(served == 3 && cli_ok && kboot_http::async_server_active_conns(srv) == 0);
    }

    // 5. `@AsyncJob` + `using var lease = job_lease_claim_using(...)`: normal completion + mid-await timeout auto-release!
    var jid1: u8[>..] = [];
    assert(kboot_queue::enqueue(db, "async_q", "fast_async_job", "{\"k\":1}", 0, 3, "", jid1).is_ok());
    var jctx = AsyncTestCtx { hits_ptr: hits_ptr };
    assert(await kboot_queue::run_worker_once(db, jctx, "async_q", kboot_ddd::now_ms(), 30000));
    assert(kboot_queue::queue_count_status(db, "async_q", "completed") == 1);

    // Enqueue a slow async job and cancel it mid-await with `tasks::timeout`: `JobLeaseGuard::dispose()` MUST requeue it!
    var jid2: u8[>..] = [];
    assert(kboot_queue::enqueue(db, "async_q", "slow_cancel_job", "{}", 0, 3, "", jid2).is_ok());
    let _, fin_job = await tasks::timeout(run_slow_job_once(db, hits_ptr), 60);
    assert(!fin_job);
    assert(kboot_queue::queue_count_status(db, "async_q", "running") == 0);
    assert(kboot_queue::queue_count_status(db, "async_q", "pending") == 1);

    // 6. `@AsyncWorkflowDef` + non-blocking `wf_wait_signal_async` + `WorkflowRunGuard`
    var wfid: u8[>..] = [];
    assert(kboot_workflow::wf_start(db, "async_order", "ws_1", "{}", wfid).is_ok());
    let wf_done, sig_ok = await tasks::join2(
        run_wf_waiter(db, hits_ptr, ffi::slice_ptr(wfid[..]), wfid.len),
        deliver_signal_delayed(db, ffi::slice_ptr(wfid[..]), wfid.len)
    );
    assert(wf_done && sig_ok);
    var wfst: u8[>..] = [];
    assert(kboot_workflow::wf_status(db, wfid[..], wfst) && wfst[..] == "completed");

    // 7. Zero-boilerplate `TestApp` in-memory Async-First harness + W3C `traceparent` propagation
    {
        using var tapp = kboot::test_app_open("TestSvc", "1.0.0");
        assert(tapp.ready);
        tapp.with_traceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
        let tctx = AsyncTestCtx { hits_ptr: hits_ptr };
        using var tresp = kboot_http::Response { .. };
        await tapp.get(tctx, "/v1/async-items/ord_testapp", tresp);
        assert(tresp.status == 200);
        var wire: u8[>..] = [];
        kboot_http::http_serialize_async_response(tresp, wire);
        assert(find(wire[..], "ord_testapp") >= 0);
        assert(find(wire[..], "traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-") >= 0);
        assert(find(wire[..], "X-Trace-Id: 4bf92f3577b34da6a3ce929d0e0e4736") >= 0);

        using var presp = kboot_http::Response { .. };
        await tapp.post_json(tctx, "/v1/async-echo", "{\"k\":42}", presp);
        assert(presp.status == 201);

        // 8. Declarative `@HealthCheck("upstream")` Actuator `/ready` (200 UP & 503 DOWN)
        using var r_up = kboot_http::Response { .. };
        await tapp.get(tctx, "/ready", r_up);
        assert(r_up.status == 200);
        var w_up: u8[>..] = [];
        kboot_http::http_serialize_async_response(r_up, w_up);
        assert(find(w_up[..], "\"upstream\":\"ok\"") >= 0);

        let down_ctx = AsyncTestCtx { hits_ptr: hits_ptr, upstream_ok: false };
        using var r_dn = kboot_http::Response { .. };
        await tapp.get(down_ctx, "/ready", r_dn);
        assert(r_dn.status == 503);
        var w_dn: u8[>..] = [];
        kboot_http::http_serialize_async_response(r_dn, w_dn);
        assert(find(w_dn[..], "\"upstream\":\"unavailable\"") >= 0);
    }

    // 9. Live HTTP/1.1 Keep-Alive connection reuse (3 requests over 1 TCP socket) + clean drain
    {
        using var srv_ka = kboot_http::async_server_open_using("127.0.0.1", 0);
        assert(kboot_http::async_server_valid(srv_ka));
        let kport = kboot_http::async_server_port(srv_ka);
        let served_ka, ka_ok = await tasks::join2(
            run_async_server_loop_task(srv_ka, db, hits_ptr),
            run_keepalive_single_socket_client(kport)
        );
        assert(served_ka == 3 && ka_ok && kboot_http::async_server_active_conns(srv_ka) == 0);
    }

    return true;
}

fn main() {
    assert(run_async_routes_e2e().join());
    print("kboot async-first & using E2E unit tests passed!");
}
