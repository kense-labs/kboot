// Full-Platform Native Multi-Threaded E2E Test Suite
// Exercises real loopback TCP servers across all core network subsystems:
//   1. Multi-worker Reactor (`serve_worker_loop`, `serve_reactor_loop`, `serve_app`, `serve_forever`)
//   2. PostgreSQL v3 Wire Protocol (`pg_connect_scram_only`, `pg_connect`, `pg_exec_simple`, `pg_exec_params`)
//   3. Redis RESP2 Wire Protocol (`redis_connect`, `redis_exec`, `redis_exec_raw`, `redis_publish`)
//   4. Service Mesh RPC & Signed Outbox Webhook Relay (`rpc_post_json`, `rpc_call_raw`, `mesh_relay_outbox_once`)
//   5. Outbound HTTP/1.1 Client (`client_request`: 100 Continue + chunked, EOF-delimited, HEAD)
import std;
import net;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_http;
import kboot_orm;
import kboot_realtime;
import kboot_queue;
import kboot_mesh;

// --- Shared App Context & Declarative Routes for Reactor / serve_app E2E ---

struct ReactorCtx {
    db: Db,
    hits: i64 = 0,
}

struct PingReq { msg: u8[..63] = "" }
struct PingResp { reply: u8[..63] = "", trace: u8[..63] = "" }

@Table("reactor_items")
struct kboot_models::ReactorItem {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",
    @Column("name", "TEXT", false)
    name: u8[..63] = "",
}

@Get("/v1/ping")
@OpenApi("Ping endpoint", "Core")
fn kboot_routes::reactor_ping(ctx: ReactorCtx&, req: Request&, resp: Response&) {
    let _ = req;
    ctx.hits += 1;
    kboot_http::resp_json(resp, 200, "{\"pong\":true}");
}

@Post("/v1/echo")
fn kboot_routes::reactor_echo(ctx: ReactorCtx&, req: Request&, resp: Response&) {
    let _ = ctx;
    kboot_http::resp_json(resp, 200, req.body[..]);
}

@Get("/v1/sse")
fn kboot_routes::reactor_sse(ctx: ReactorCtx&, req: Request&, resp: Response&) {
    let _ = ctx;
    if kboot_http::sse_begin(req.sock, "", "*", resp) {
        let _ = kboot_http::sse_send(req.sock, "hello", "{\"ok\":true}");
        let _ = kboot_http::sse_keepalive(req.sock);
        net::close(req.sock);
    }
}

@Job("default", 2)
fn kboot_jobs::reactor_noop_job(db: const Db&, ctx: ReactorCtx&,
                                job: ClaimedJob, payload: const u8[:]) -> DomainError {
    let _ = db; let _ = ctx; let _ = job; let _ = payload;
    return kboot_ddd::ok_err();
}

fn worker_handle_step(app: const kboot::AppSettings&, db: const Db&, ctx: ReactorCtx&,
                      rl: RateLimiter&, metrics: kboot_config::Metrics&,
                      is_tick: bool, req: Request&, resp: Response&, now: i64) {
    if is_tick {
        kboot::run_app_tick(db, ctx, now);
    } else {
        kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, rq, rs, role =>
            let _ = c; let _ = rq; let _ = rs; let _ = role; true
        };
    }
}

thread_fn reactor_worker_entry(lfd: i64, pool: u64, wid: i32) {
    var app = kboot::configure("ReactorE2E", "1.0.0");
    app.expose_internal_endpoints = true;
    app.keepalive_timeout_ms = 180;
    app.keepalive_max_requests = 75;
    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot::bootstrap_app(db)));
    var ctx = ReactorCtx { db: db, .. };
    var rl = RateLimiter { .. };
    var metrics = kboot_config::Metrics { .. };
    kboot_config::metric_inc(metrics, "reactor_worker_started", 1);

    let rc = kboot::serve_worker_loop(app, lfd, pool, wid, 40) { is_tick, req, resp, now =>
        worker_handle_step(app, db, ctx, rl, metrics, is_tick, req, resp, now);
    };
    assert(rc == 0);
}

thread_fn serve_app_client(port: i32) {
    var ready = false;
    for _ in 50 {
        let s = net::connect_tcp("127.0.0.1", port, 200);
        if s > 0 { net::close(s); ready = true; break; }
        sleep_ms(20);
    }
    assert(ready);

    var rh: u8[>..] = [];
    var rb: u8[>..] = [];
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/health", "", "", "", 2000, rh, rb) == 200);
    assert(find(rb, "\"status\":\"ok\"") >= 0);
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/ready", "", "", "", 2000, rh, rb) == 200);
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/metrics", "", "", "", 2000, rh, rb) == 200);
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/openapi.json", "", "", "", 2000, rh, rb) == 200);
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/_routes", "", "", "", 2000, rh, rb) == 200);
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/v1/ping", "", "", "", 2000, rh, rb) == 200);
    assert(find(rb, "\"pong\":true") >= 0);
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/does-not-exist", "", "", "", 2000, rh, rb) == 404);
    sleep_ms(80);
    request_cancel();
}

fn read_all_with_timeout(sock: i64, out: u8[>..]&, max_ms: i64) {
    let deadline = clock_ns() + max_ms * 1000000;
    loop {
        if clock_ns() > deadline { break; }
        if net::poll_read(sock, 50) <= 0 { continue; }
        let n = net::read(sock, out, 16384);
        if n <= 0 { break; }
    }
}

// --- Mock PostgreSQL v3 Wire-Protocol Server (SCRAM-SHA-256 + Cleartext + Queries) ---

fn mock_pg_push_be32(out: u8[>..]&, v: i64) {
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn mock_pg_push_be16(out: u8[>..]&, v: i64) {
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn mock_pg_push_row_frames(out: u8[>..]&, v_id: const u8[:], v_name: const u8[:], null_note: bool) {
    var tb: u8[>..] = [];
    mock_pg_push_be16(tb, 3);
    tb.append("id"); tb.push(0); for _ in 18 { tb.push(0); }
    tb.append("name"); tb.push(0); for _ in 18 { tb.push(0); }
    tb.append("note"); tb.push(0); for _ in 18 { tb.push(0); }
    out.push('T'); mock_pg_push_be32(out, 4 + tb.len); out.append(tb[..]);

    var db: u8[>..] = [];
    mock_pg_push_be16(db, 3);
    mock_pg_push_be32(db, v_id.len); db.append(v_id);
    mock_pg_push_be32(db, v_name.len); db.append(v_name);
    if null_note {
        db.push(0xFF); db.push(0xFF); db.push(0xFF); db.push(0xFF);
    } else {
        mock_pg_push_be32(db, 2); db.append("ok");
    }
    out.push('D'); mock_pg_push_be32(out, 4 + db.len); out.append(db[..]);

    out.push('C'); mock_pg_push_be32(out, 4 + 9); out.append("SELECT 1"); out.push(0);
    out.push('Z'); mock_pg_push_be32(out, 5); out.push('I');
}

thread_fn mock_pg_server(lfd: i64, mode: i32) {
    let conns = if mode == 1 { 2 } else { 1 };
    for _ in conns {
        let cfd = net::accept(lfd, 3000);
        if cfd < 0 { break; }
        let _ = net::set_timeout(cfd, 3000, 3000);
        var rbuf: u8[>..] = [];
        let n0 = net::read(cfd, rbuf, 4096);
        if n0 <= 0 { net::close(cfd); continue; }

        if mode == 1 {
            var r3: u8[>..] = [];
            r3.push('R'); mock_pg_push_be32(r3, 8); mock_pg_push_be32(r3, 3);
            let _ = net::write_all(cfd, r3[..]);
            rbuf.clear();
            let np = net::read(cfd, rbuf, 1024);
            if np > 0 && rbuf[0] == 'p' {
                var okf: u8[>..] = [];
                okf.push('R'); mock_pg_push_be32(okf, 8); mock_pg_push_be32(okf, 0);
                okf.push('Z'); mock_pg_push_be32(okf, 5); okf.push('I');
                let _ = net::write_all(cfd, okf[..]);
                rbuf.clear();
                let _ = net::read(cfd, rbuf, 1024);
            }
            net::close(cfd);
            continue;
        }

        var r10: u8[>..] = [];
        let mechs = "SCRAM-SHA-256\0\0";
        r10.push('R'); mock_pg_push_be32(r10, 8 + mechs.len); mock_pg_push_be32(r10, 10); r10.append(mechs);
        let _ = net::write_all(cfd, r10[..]);

        rbuf.clear();
        let n1 = net::read(cfd, rbuf, 4096);
        if n1 <= 0 { net::close(cfd); break; }
        let r_idx = find(rbuf[..], "n,,n=,r=");
        if r_idx < 0 { net::close(cfd); break; }
        var c_nonce: u8[>..] = [];
        c_nonce.append(rbuf[r_idx + 8..]);
        var cf_bare: u8[>..] = [];
        format(cf_bare, "n=,r=", c_nonce[..]);
        var srv_first: u8[>..] = [];
        format(srv_first, "r=", c_nonce[..], "SRVNONCE99,s=c2FsdDEyMzQ1Njc4,i=4096");

        var r11: u8[>..] = [];
        r11.push('R'); mock_pg_push_be32(r11, 8 + srv_first.len); mock_pg_push_be32(r11, 11); r11.append(srv_first[..]);
        let _ = net::write_all(cfd, r11[..]);

        rbuf.clear();
        let n2 = net::read(cfd, rbuf, 4096);
        if n2 <= 0 { net::close(cfd); break; }

        var tmp_cf: u8[>..] = [];
        var srv_sig: u8[>..] = [];
        let _ = kboot_orm::pg_scram_compute_final("pgpass123", c_nonce[..], cf_bare[..], srv_first[..], tmp_cf, srv_sig);
        var sf_pay: u8[>..] = [];
        if mode == 2 {
            sf_pay.append("v=BADSIGNATURE000000000000000000000000000000=");
        } else {
            format(sf_pay, "v=", srv_sig[..]);
        }
        var fin: u8[>..] = [];
        fin.push('R'); mock_pg_push_be32(fin, 8 + sf_pay.len); mock_pg_push_be32(fin, 12); fin.append(sf_pay[..]);
        fin.push('R'); mock_pg_push_be32(fin, 8); mock_pg_push_be32(fin, 0);
        fin.push('Z'); mock_pg_push_be32(fin, 5); fin.push('I');
        let _ = net::write_all(cfd, fin[..]);

        if mode == 2 { net::close(cfd); break; }

        for _ in 3 {
            rbuf.clear();
            let nq = net::read(cfd, rbuf, 4096);
            if nq <= 0 { break; }
            var resp: u8[>..] = [];
            if rbuf[0] == 'Q' {
                if find(rbuf[..], "FAIL_ERR") >= 0 {
                    resp.push('E'); mock_pg_push_be32(resp, 4 + 8); resp.append("SERROR\0\0");
                    resp.push('Z'); mock_pg_push_be32(resp, 5); resp.push('I');
                } else {
                    mock_pg_push_row_frames(resp, "1", "alice", true);
                }
            } else if rbuf[0] == 'P' {
                resp.push('1'); mock_pg_push_be32(resp, 4);
                resp.push('2'); mock_pg_push_be32(resp, 4);
                mock_pg_push_row_frames(resp, "2", "bob", false);
            }
            let _ = net::write_all(cfd, resp[..]);
        }
        net::close(cfd);
    }
    net::close(lfd);
}

// --- Mock Redis RESP2 TCP Server ---

thread_fn mock_redis_server(lfd: i64) {
    let cfd = net::accept(lfd, 3000);
    if cfd >= 0 {
        let _ = net::set_timeout(cfd, 3000, 3000);
        for _ in 12 {
            var buf: u8[>..] = [];
            let n = net::read(cfd, buf, 4096);
            if n <= 0 { break; }
            if find(buf[..], "PING") >= 0 {
                let _ = net::write_all(cfd, "+PONG\r\n");
            } else if find(buf[..], "PIPE2") >= 0 {
                let _ = net::write_all(cfd, "+P1\r\n+P2\r\n");
            } else if find(buf[..], "GARBAGE") >= 0 {
                let _ = net::write_all(cfd, "???INVALID\r\n");
            } else if find(buf[..], "PUBLISH") >= 0 {
                let _ = net::write_all(cfd, ":3\r\n");
            } else if find(buf[..], "SET") >= 0 {
                let _ = net::write_all(cfd, "+OK\r\n");
            } else if find(buf[..], "GET") >= 0 && find(buf[..], "nilkey") >= 0 {
                let _ = net::write_all(cfd, "$-1\r\n");
            } else if find(buf[..], "GET") >= 0 {
                let _ = net::write_all(cfd, "$5\r\nhe");
                sleep_ms(5);
                let _ = net::write_all(cfd, "llo\r\n");
            } else if find(buf[..], "BADCMD") >= 0 {
                let _ = net::write_all(cfd, "-ERR unknown command\r\n");
            } else if find(buf[..], "QUIT") >= 0 {
                let _ = net::write_all(cfd, "+BYE\r\n");
                break;
            } else {
                let _ = net::write_all(cfd, "*-1\r\n");
            }
        }
        net::close(cfd);
    }
    net::close(lfd);
}

// --- Mock Service Mesh HTTP Downstream Server ---

thread_fn mesh_mock_http_server(lfd: i64, expected_reqs: i64) {
    for _ in expected_reqs {
        let cfd = net::accept(lfd, 2000);
        if cfd < 0 { break; }
        var req = kboot_http::Request { .. };
        let ok = kboot_http::read_request(cfd, 2000, req);
        var quit = false;
        if ok == 1 {
            var resp = kboot_http::Response { .. };
            if req.path[..] == "/quit" {
                kboot_http::resp_json(resp, 200, "{\"bye\":true}");
                quit = true;
            } else if req.path[..] == "/ok" {
                kboot_http::resp_json(resp, 200, "{\"reply\":\"pong\",\"trace\":\"trc-1\"}");
            } else if req.path[..] == "/badjson" {
                kboot_http::resp_json(resp, 200, "not-valid-json");
            } else if req.path[..] == "/fail" {
                kboot_http::resp_json(resp, 503, "{\"err\":\"busy\"}");
            } else if req.path[..] == "/bad400" {
                kboot_http::resp_json(resp, 400, "{\"err\":\"bad\"}");
            } else if req.path[..] == "/hook-ok" {
                kboot_http::resp_json(resp, 200, "{\"accepted\":true}");
            } else if req.path[..] == "/hook-fail" {
                kboot_http::resp_json(resp, 500, "{\"accepted\":false}");
            } else {
                kboot_http::resp_json(resp, 404, "{}");
            }
            let _ = kboot_http::write_response(cfd, resp);
        }
        net::close(cfd);
        if quit { break; }
    }
    net::close(lfd);
}

// --- Mock HTTP Client Test Responder (100 Continue + chunked, EOF, HEAD) ---

thread_fn mock_client_resp_server(lfd: i64) {
    for i in 3 {
        let cfd = net::accept(lfd, 2000);
        if cfd < 0 { break; }
        var req_raw: u8[>..] = [];
        let _ = net::read(cfd, req_raw, 4096);
        if i == 0 {
            let _ = net::write_all(cfd, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n");
        } else if i == 1 {
            let _ = net::write_all(cfd, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\neof-payload");
        } else {
            let _ = net::write_all(cfd, "HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n");
        }
        net::close(cfd);
    }
    net::close(lfd);
}

fn test_reactor_and_serve_app() {
    var bad_db = Db { handle: 0 };
    var resp503 = Response { .. };
    kboot::handle_ready(bad_db, resp503);
    assert(resp503.status == 503 && find(resp503.body, "unavailable") >= 0);

    reset_cancel();
    let lfd = kboot_http::listen_open_raw("127.0.0.1", 0, 0);
    assert(lfd > 0);
    let port = net::local_port(lfd);
    let pool = kboot_http::pool_create_raw(2);
    assert(pool != 0);
    let w0 = thread_spawn(reactor_worker_entry, lfd, pool, 0);
    let w1 = thread_spawn(reactor_worker_entry, lfd, pool, 1);
    sleep_ms(30);

    var rh: u8[>..] = [];
    var rb: u8[>..] = [];
    assert(kboot_http::client_request("127.0.0.1", port, "GET", "/health", "", "", "", 2000, rh, rb) == 200);
    assert(kboot_http::client_request("127.0.0.1", port, "POST", "/v1/echo", "application/json", "", "{\"a\":42}", 2000, rh, rb) == 200);
    assert(find(rb, "\"a\":42") >= 0);

    // Fragmented request
    let c_frag = net::connect_tcp("127.0.0.1", port, 2000);
    assert(c_frag > 0);
    assert(net::write_all(c_frag, "GET /v1/pi"));
    sleep_ms(35);
    assert(net::write_all(c_frag, "ng HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"));
    var frag_resp: u8[>..] = [];
    read_all_with_timeout(c_frag, frag_resp, 1500);
    net::close(c_frag);
    assert(find(frag_resp, "200 OK") >= 0 && find(frag_resp, "\"pong\":true") >= 0);

    // Chunked POST + 76 pipelined requests (>64 burst limit & >75 keepalive_max_requests)
    let c_pipe = net::connect_tcp("127.0.0.1", port, 2000);
    assert(c_pipe > 0);
    let _ = net::set_timeout(c_pipe, 2000, 2000);
    var pipe_wire: u8[>..] = [];
    pipe_wire.append("POST /v1/echo HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n9\r\n{\"c\":123}\r\n0\r\n\r\n");
    for _ in 76 { pipe_wire.append("GET /v1/ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"); }
    assert(net::write_all(c_pipe, pipe_wire[..]));
    var pipe_resp: u8[>..] = [];
    read_all_with_timeout(c_pipe, pipe_resp, 2000);
    net::close(c_pipe);
    assert(find(pipe_resp, "{\"c\":123}") >= 0 && find(pipe_resp, "Connection: close") >= 0);

    // SSE streamed handoff (st==3 + reactor_detach_peer)
    let c_sse = net::connect_tcp("127.0.0.1", port, 2000);
    assert(c_sse > 0);
    assert(net::write_all(c_sse, "GET /v1/sse HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"));
    var sse_resp: u8[>..] = [];
    read_all_with_timeout(c_sse, sse_resp, 1500);
    net::close(c_sse);
    assert(find(sse_resp, "text/event-stream") >= 0 && find(sse_resp, "event: hello") >= 0);

    // Pass-5 E2E: pipelined Request 1 + Expect: 100-continue fragmented Request 2 over live multi-worker reactor
    let c_100 = net::connect_tcp("127.0.0.1", port, 2000);
    assert(c_100 > 0);
    let _ = net::set_timeout(c_100, 2000, 2000);
    assert(net::write_all(c_100,
        "POST /v1/echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\n\r\nfirstPOST /v1/echo HTTP/1.1\r\nHost: 127.0.0.1\r\nExpect: 100-continue\r\nContent-Length: 10\r\nConnection: close\r\n\r\n"));
    sleep_ms(50);
    assert(net::write_all(c_100, "part1"));
    sleep_ms(30);
    assert(net::write_all(c_100, "part2"));
    var r100: u8[>..] = [];
    read_all_with_timeout(c_100, r100, 2000);
    net::close(c_100);
    let i_first = find(r100, "first");
    let i_cont = find(r100, "100 Continue");
    assert(i_first >= 0 && i_cont > i_first);
    assert(find(r100[i_cont + 12..], "100 Continue") < 0);
    assert(find(r100, "part1part2") >= 0);

    // Slowloris partial header timeout eviction
    let c_slow = net::connect_tcp("127.0.0.1", port, 2000);
    assert(c_slow > 0);
    let _ = net::set_timeout(c_slow, 2000, 2000);
    assert(net::write_all(c_slow, "GET /slow HTTP/1.1\r\nHost: x\r\n"));
    sleep_ms(260);
    var slow_out: u8[>..] = [];
    assert(net::read(c_slow, slow_out, 64) <= 0);
    net::close(c_slow);

    request_cancel();
    thread_wait(w0);
    thread_wait(w1);
    kboot_http::listen_close_raw(lfd);
    kboot_http::pool_free_raw(pool);

    // Full declarative serve_app + serve_forever E2E
    reset_cancel();
    let probe = net::listen_tcp("127.0.0.1", 0);
    let app_port = net::local_port(probe);
    net::close(probe);

    var app2 = kboot::configure("ServeAppE2E", "1.0.0");
    app2.port = app_port;
    app2.expose_internal_endpoints = true;
    var db2, e2 = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(e2));
    defer kboot_orm::db_close(db2);
    assert(!kboot_ddd::is_err(kboot::bootstrap_app(db2)));
    var ctx2 = ReactorCtx { db: db2, .. };
    var rl2 = RateLimiter { .. };
    var metrics2 = kboot_config::Metrics { .. };

    let ctid = thread_spawn(serve_app_client, app_port);
    let rc2 = kboot::serve_app(app2, db2, ctx2, rl2, metrics2, 40) { c, req, resp, role =>
        let _ = c; let _ = req; let _ = resp; let _ = role; true
    };
    thread_wait(ctid);
    assert(rc2 == 0);
    reset_cancel();
}

fn test_pg_v3_wire_e2e() {
    let pg_l0 = net::listen_tcp("127.0.0.1", 0);
    let pg_p0 = net::local_port(pg_l0);
    let pg_t0 = thread_spawn(mock_pg_server, pg_l0, 0);
    let pg_sock = kboot_orm::pg_connect_scram_only("127.0.0.1", pg_p0, "pguser", "pgpass123", "pgdb", 3000);
    assert(pg_sock > 0);
    var pg_rows1: u8[>..] = [];
    assert(kboot_orm::pg_exec_simple(pg_sock, "SELECT id, name, note FROM users", pg_rows1) == 1);
    assert(find(pg_rows1, "\"name\":\"alice\"") >= 0 && find(pg_rows1, "\"note\":null") >= 0);
    var pg_params: u8[..255][>..<] = [];
    pg_params.push("2");
    var pg_rows2: u8[>..] = [];
    assert(kboot_orm::pg_exec_params(pg_sock, "SELECT id, name, note FROM users WHERE id = $1", pg_params, pg_rows2) == 1);
    assert(find(pg_rows2, "\"name\":\"bob\"") >= 0 && find(pg_rows2, "\"note\":\"ok\"") >= 0);
    var pg_rows3: u8[>..] = [];
    assert(kboot_orm::pg_exec_simple(pg_sock, "SELECT FAIL_ERR", pg_rows3) < 0);
    net::close(pg_sock);
    thread_wait(pg_t0);

    let pg_l1 = net::listen_tcp("127.0.0.1", 0);
    let pg_p1 = net::local_port(pg_l1);
    let pg_t1 = thread_spawn(mock_pg_server, pg_l1, 1);
    assert(kboot_orm::pg_connect_scram_only("127.0.0.1", pg_p1, "u", "pw", "d", 3000) < 0);
    let pg_clear = kboot_orm::pg_connect("127.0.0.1", pg_p1, "u", "pw", "d", 3000);
    assert(pg_clear > 0);
    net::close(pg_clear);
    thread_wait(pg_t1);

    let pg_l2 = net::listen_tcp("127.0.0.1", 0);
    let pg_p2 = net::local_port(pg_l2);
    let pg_t2 = thread_spawn(mock_pg_server, pg_l2, 2);
    assert(kboot_orm::pg_connect_scram_only("127.0.0.1", pg_p2, "pguser", "pgpass123", "pgdb", 3000) < 0);
    thread_wait(pg_t2);

    var ready_wire: u8[>..] = [];
    ready_wire.push('Z'); mock_pg_push_be32(ready_wire, 5); ready_wire.push('I');
    assert(kboot_orm::pg_check_ready(ready_wire[..]) == 1);
}

fn test_redis_resp2_e2e() {
    let rl = net::listen_tcp("127.0.0.1", 0);
    let rport = net::local_port(rl);
    let rtid = thread_spawn(mock_redis_server, rl);
    var rc = kboot_realtime::redis_connect("127.0.0.1", rport, 3000);
    assert(rc.connected);

    var rcmd: u8[>..] = []; var rrep: u8[>..] = [];
    kboot_realtime::resp_cmd2("PING", "x", rcmd);
    assert(kboot_realtime::redis_exec(rc, rcmd[..], rrep) == 1 && rrep[..] == "PONG");
    rcmd.clear(); rrep.clear();
    kboot_realtime::resp_cmd_set_px("k1", "v1", 5000, rcmd);
    assert(kboot_realtime::redis_exec(rc, rcmd[..], rrep) == 1 && rrep[..] == "OK");
    rcmd.clear(); rrep.clear();
    kboot_realtime::resp_cmd2("GET", "k1", rcmd);
    assert(kboot_realtime::redis_exec(rc, rcmd[..], rrep) == 1 && rrep[..] == "hello");
    rcmd.clear(); rrep.clear();
    kboot_realtime::resp_cmd2("GET", "nilkey", rcmd);
    assert(kboot_realtime::redis_exec(rc, rcmd[..], rrep) == 0);
    assert(kboot_realtime::redis_publish(rc, "chan1", "msg1"));
    assert(kboot_realtime::redis_publish_checked(rc, "chan1", "msg2"));
    rcmd.clear(); rrep.clear();
    kboot_realtime::resp_cmd2("BADCMD", "x", rcmd);
    assert(kboot_realtime::redis_exec(rc, rcmd[..], rrep) == -1);
    rcmd.clear(); rrep.clear();
    kboot_realtime::resp_cmd2("QUIT", "x", rcmd);
    assert(kboot_realtime::redis_exec_raw(rc, rcmd[..], rrep) == 1 && rrep[..] == "BYE");
    kboot_realtime::redis_close(rc);
    assert(!rc.connected);
    thread_wait(rtid);

    // Pipelined rx_buf carry-over
    let rl2 = net::listen_tcp("127.0.0.1", 0);
    let rp2 = net::local_port(rl2);
    let rt2 = thread_spawn(mock_redis_server, rl2);
    var rc2 = kboot_realtime::redis_connect("127.0.0.1", rp2, 2000);
    assert(rc2.connected);
    var pcmd: u8[>..] = []; var prep: u8[>..] = [];
    kboot_realtime::resp_cmd2("PIPE2", "x", pcmd);
    assert(kboot_realtime::redis_exec(rc2, pcmd[..], prep) == 1 && prep[..] == "P1");
    pcmd.clear(); prep.clear();
    kboot_realtime::resp_cmd2("QUIT", "x", pcmd);
    assert(kboot_realtime::redis_exec(rc2, pcmd[..], prep) == 1 && prep[..] == "P2");
    kboot_realtime::redis_close(rc2);
    thread_wait(rt2);

    // Malformed reply & EOF disconnect
    let rl3 = net::listen_tcp("127.0.0.1", 0);
    let rp3 = net::local_port(rl3);
    let rt3 = thread_spawn(mock_redis_server, rl3);
    var rc3 = kboot_realtime::redis_connect("127.0.0.1", rp3, 2000);
    assert(rc3.connected);
    var mcmd: u8[>..] = []; var mrep: u8[>..] = [];
    kboot_realtime::resp_cmd2("GARBAGE", "x", mcmd);
    assert(kboot_realtime::redis_exec_raw(rc3, mcmd[..], mrep) == -1);
    mcmd.clear(); mrep.clear();
    kboot_realtime::resp_cmd2("QUIT", "x", mcmd);
    assert(kboot_realtime::redis_exec(rc3, mcmd[..], mrep) == 1);
    assert(kboot_realtime::redis_exec(rc3, mcmd[..], mrep) == -1 && !rc3.connected);
    thread_wait(rt3);
}

fn test_mesh_rpc_and_outbox_e2e() {
    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot_orm::init_framework_tables(db)));
    assert(!kboot_ddd::is_err(kboot_mesh::init_mesh_tables(db)));

    let lfd = net::listen_tcp("127.0.0.1", 0);
    let port = net::local_port(lfd);
    let tid = thread_spawn(mesh_mock_http_server, lfd, 32);

    let now_live = kboot_ddd::now_ms();
    assert(!kboot_ddd::is_err(kboot_mesh::service_register(db, "mocksvc", "m-0", "127.0.0.1", port, 60000, now_live)));
    var cb_live = kboot_mesh::CircuitBreaker { failure_threshold: 2, reset_timeout_ms: 5000, half_open_max_probes: 1, success_threshold: 1, .. };
    var rr_live: i64 = 0; var st_live: i32 = 0; var rb_live: u8[>..] = [];

    var presp = PingResp { .. };
    let e_ok = kboot_mesh::rpc_post_json(db, "mocksvc", "/ok", PingReq { msg: "hi" }, presp, "trc-1", "idem-1", "tok-1", cb_live, rr_live, 3000, st_live);
    assert(!kboot_ddd::is_err(e_ok) && st_live == 200 && presp.reply[..] == "pong");
    let e_badj = kboot_mesh::rpc_post_json(db, "mocksvc", "/badjson", PingReq { msg: "hi" }, presp, "trc-1b", "idem-1b", "", cb_live, rr_live, 3000, st_live);
    assert(kboot_ddd::is_err(e_badj));
    let e_400 = kboot_mesh::rpc_call_raw(db, "mocksvc", "POST", "/bad400", "{}", "", "", "", cb_live, rr_live, 3000, 2, st_live, rb_live);
    assert(!kboot_ddd::is_err(e_400) && st_live == 400);
    let e_503 = kboot_mesh::rpc_call_raw(db, "mocksvc", "GET", "/fail", "", "trc-2", "", "", cb_live, rr_live, 3000, 2, st_live, rb_live);
    assert(kboot_ddd::is_err(e_503) && st_live == 503);

    var cb_wh = kboot_mesh::CircuitBreaker { failure_threshold: 5, reset_timeout_ms: 5000, half_open_max_probes: 1, success_threshold: 1, .. };
    let r_empty, e_re = kboot_mesh::mesh_relay_outbox_once(db, "mocksvc", "/hook-ok", "wh-sec", cb_wh, rr_live, now_live, 5000, 3);
    assert(r_empty == 0 && !kboot_ddd::is_err(e_re));
    assert(!kboot_ddd::is_err(kboot_orm::db_exec(db, "INSERT INTO _kboot_outbox (event_id, aggregate_type, aggregate_id, aggregate_version, event_type, payload_json, correlation_id, created_at_ms, status, attempts, available_at_ms, lease_expires_at_ms, lease_epoch) VALUES ('ev_ok', 'Order', 'o1', 1, 'order.ok', '{\"v\":1}', 'c1', 100, 'pending', 0, 0, 0, 0)")));
    let r_pub, e_pub = kboot_mesh::mesh_relay_outbox_once(db, "mocksvc", "/hook-ok", "wh-sec", cb_wh, rr_live, now_live + 10, 5000, 3);
    assert(r_pub == 1 && !kboot_ddd::is_err(e_pub));
    assert(!kboot_ddd::is_err(kboot_orm::db_exec(db, "INSERT INTO _kboot_outbox (event_id, aggregate_type, aggregate_id, aggregate_version, event_type, payload_json, correlation_id, created_at_ms, status, attempts, available_at_ms, lease_expires_at_ms, lease_epoch) VALUES ('ev_bad', 'Order', 'o2', 1, 'order.bad', '{not-json', 'c2', 100, 'pending', 0, 0, 0, 0)")));
    let r_bad, e_bad = kboot_mesh::mesh_relay_outbox_once(db, "mocksvc", "/hook-ok", "wh-sec", cb_wh, rr_live, now_live + 20, 5000, 3);
    assert(r_bad == -1 && kboot_ddd::is_err(e_bad));
    assert(kboot_orm::outbox_count_status(db, "dead_letter") == 1); // Pass-5: poison-pill JSON dead-letters immediately!
    assert(!kboot_ddd::is_err(kboot_orm::db_exec(db, "INSERT INTO _kboot_outbox (event_id, aggregate_type, aggregate_id, aggregate_version, event_type, payload_json, correlation_id, created_at_ms, status, attempts, available_at_ms, lease_expires_at_ms, lease_epoch) VALUES ('ev_500', 'Order', 'o3', 1, 'order.err', '{\"v\":3}', 'c3', 100, 'pending', 0, 0, 0, 0)")));
    let r_500, e_500 = kboot_mesh::mesh_relay_outbox_once(db, "mocksvc", "/hook-fail", "wh-sec", cb_wh, rr_live, now_live + 30, 5000, 3);
    assert(r_500 == -1 && kboot_ddd::is_err(e_500));

    var cb_q = kboot_mesh::CircuitBreaker { failure_threshold: 5, reset_timeout_ms: 5000, half_open_max_probes: 1, success_threshold: 1, .. };
    let _ = kboot_mesh::rpc_call_raw(db, "mocksvc", "GET", "/quit", "", "", "", "", cb_q, rr_live, 1000, 1, st_live, rb_live);
    thread_wait(tid);
}

fn test_http_client_e2e() {
    let cl_l = net::listen_tcp("127.0.0.1", 0);
    let cl_p = net::local_port(cl_l);
    let cl_t = thread_spawn(mock_client_resp_server, cl_l);
    var cl_h: u8[>..] = []; var cl_b: u8[>..] = [];
    assert(kboot_http::client_request("127.0.0.1", cl_p, "POST", "/chunked", "text/plain", "X-Test: 1", "hi", 2000, cl_h, cl_b) == 200);
    assert(cl_b[..] == "hello world");
    assert(kboot_http::client_request("127.0.0.1", cl_p, "GET", "/eof", "", "", "", 2000, cl_h, cl_b) == 200);
    assert(cl_b[..] == "eof-payload");
    assert(kboot_http::client_request("127.0.0.1", cl_p, "HEAD", "/head", "", "", "", 2000, cl_h, cl_b) == 200);
    assert(cl_b.len == 0);
    thread_wait(cl_t);
}

thread_fn ws_client_drain_worker(sock: i64) {
    var got: u8[>..] = [];
    read_all_with_timeout(sock, got, 1500);
    net::close(sock);
    assert(find(got, "ping-msg") >= 0);
}

fn test_wshub_concurrent_e2e() {
    let wl = net::listen_tcp("127.0.0.1", 0);
    assert(wl > 0);
    defer net::close(wl);
    let wport = net::local_port(wl);
    var hub = kboot_realtime::WsHub { .. };

    let c1 = net::connect_tcp("127.0.0.1", wport, 1000);
    let p1 = net::accept(wl, 1000);
    let c2 = net::connect_tcp("127.0.0.1", wport, 1000);
    let p2 = net::accept(wl, 1000);
    let g1 = kboot_realtime::ws_hub_subscribe_gen(hub, "room_live", "u1", p1);
    let g2 = kboot_realtime::ws_hub_subscribe_gen(hub, "room_live", "u2", p2);
    assert(g1 > 0 && g2 > g1);

    let t1 = thread_spawn(ws_client_drain_worker, c1);
    let t2 = thread_spawn(ws_client_drain_worker, c2);
    assert(kboot_realtime::ws_hub_broadcast_text(hub, "room_live", "ping-msg") == 2);
    assert(kboot_realtime::ws_hub_close_client_fenced(hub, p1, g1));
    assert(!kboot_realtime::ws_hub_close_client_fenced(hub, p1, g1)); // stale second close never double-closes!
    assert(kboot_realtime::ws_hub_broadcast_text(hub, "room_live", "ping-msg") == 1);
    assert(kboot_realtime::ws_hub_close_client_fenced(hub, p2, g2));
    thread_wait(t1);
    thread_wait(t2);
    assert(kboot_realtime::ws_hub_room_count(hub, "room_live") == 0);
}

fn main() {
    test_reactor_and_serve_app();
    test_pg_v3_wire_e2e();
    test_redis_resp2_e2e();
    test_mesh_rpc_and_outbox_e2e();
    test_http_client_e2e();
    test_wshub_concurrent_e2e();
    print("kboot full-platform native multi-threaded E2E suite passed!");
}
