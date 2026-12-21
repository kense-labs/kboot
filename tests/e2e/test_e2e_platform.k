// Full-Platform Native Multi-Threaded E2E Test Suite
// Exercises real loopback TCP servers across all core network subsystems:
//   1. Multi-worker Reactor (`serve_worker_loop`, `serve_reactor_loop`, `serve_app`, `serve_forever`)
//   2. PostgreSQL v3 Wire Protocol (`pg_connect_scram_only`, `pg_connect`, `pg_exec_simple`, `pg_exec_params`)
//   3. Redis RESP2 Wire Protocol (`redis_connect`, `redis_exec`, `redis_exec_raw`, `redis_publish`)
//   4. Service Mesh RPC & Signed Outbox Webhook Relay (`rpc_post_json`, `rpc_call_raw`, `mesh_relay_outbox_once`)
//   5. Outbound HTTP/1.1 Client (`client_request`: 100 Continue + chunked, EOF-delimited, HEAD)
import std;
import net;
import tls;
import tasks;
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

@GetSync("/v1/ping")
@OpenApiSync("Ping endpoint", "Core")
fn kboot_routes::reactor_ping(ctx: ReactorCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = req;
    ctx.hits += 1;
    kboot_http::resp_json(resp, 200, "{\"pong\":true}");
}

@PostSync("/v1/echo")
fn kboot_routes::reactor_echo(ctx: ReactorCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = ctx;
    kboot_http::resp_json(resp, 200, req.body[..]);
}

@GetSync("/v1/sse")
fn kboot_routes::reactor_sse(ctx: ReactorCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = ctx;
    if kboot_http::sse_begin(req.sock, "", "*", resp) {
        let _ = kboot_http::sse_send(req.sock, "hello", "{\"ok\":true}");
        let _ = kboot_http::sse_keepalive(req.sock);
        net::close(req.sock);
    }
}

@JobSync("default", 2)
fn kboot_jobs::reactor_noop_job(db: const Db&, ctx: ReactorCtx&,
                                job: ClaimedJob, payload: const u8[:]) -> DomainError {
    let _ = db; let _ = ctx; let _ = job; let _ = payload;
    return kboot_ddd::ok_err();
}

fn worker_handle_step(app: const kboot::AppSettings&, db: const Db&, ctx: ReactorCtx&,
                      rl: RateLimiter&, metrics: kboot_config::Metrics&,
                      is_tick: bool, req: RequestSync&, resp: ResponseSync&, now: i64) {
    if is_tick {
        kboot::run_app_tick_sync(db, ctx, now);
    } else {
        kboot::handle_app_request_sync(app, db, ctx, rl, metrics, req, resp) { c, rq, rs, role =>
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
        var req = kboot_http::RequestSync { .. };
        let ok = kboot_http::read_request(cfd, 2000, req);
        var quit = false;
        if ok == 1 {
            var resp = kboot_http::ResponseSync { .. };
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
    var resp503 = ResponseSync { .. };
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

    // Pass-5 E2E: pipelined RequestSync 1 + Expect: 100-continue fragmented RequestSync 2 over live multi-worker reactor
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
    let rc2 = kboot::serve_app_sync(app2, db2, ctx2, rl2, metrics2, 40) { c, req, resp, role =>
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

thread_fn pool_tenant_worker(pool_ptr: u64, org_tag: i64) {
    let pool = kboot_orm::DbPool { ptr: pool_ptr, is_pg: false, url: "/tmp/kboot_e2e_pool_tenant.db" };
    var org: u8[>..] = [];
    format(org, "org_", org_tag);
    for iter in 12 {
        var rid: u8[>..] = [];
        format(rid, "req_", org_tag, "_", iter);
        let sc = kboot_ddd::project_scope_new(org[..], "proj_shared", "worker", 1, rid[..]);
        var h: u8[>..] = [];
        let e = kboot_orm::db_pool_with_tenant(pool, sc) { db =>
            let rec = kboot_ddd::MeterReceipt {
                org_id: sc.org_id, project_id: sc.project_id, actor_id: sc.actor_id,
                request_id: sc.request_id, metric: "infer.tok", resource_id: "m1",
                generation: 1, units: 5, subject_version: 1, occurred_at_ms: 1000,
            };
            let _, me = kboot_orm::meter_record_idempotent(db, rec);
            me.and_then() { kboot_orm::audit_append_chained(db, sc, "infer", "model", "m1", "{}", h) }
        };
        assert(e.is_ok());
    }
}

fn test_kense_platform_multithread_e2e() {
    // 1. Multi-threaded DbPool with 2-connection cap shared by 4 concurrent tenant workers
    let db_path = "/tmp/kboot_e2e_pool_tenant.db";
    let _ = delete_file(db_path);
    defer { let _ = delete_file(db_path); };

    var init_db, e0 = kboot_orm::db_open_sqlite(db_path);
    assert(e0.is_ok());
    assert(kboot_orm::init_governance_tables(init_db).is_ok());
    assert(kboot_mesh::init_stream_offset_tables(init_db).is_ok());
    assert(kboot_workflow::init_workflow_tables(init_db).is_ok());
    assert(kboot_workflow::init_workflow_guard_tables(init_db).is_ok());
    kboot_orm::db_close(init_db);

    var pool, ep = kboot_orm::db_pool_open(kboot_orm::DbPoolConfig { url: db_path, max_conns: 2, acquire_timeout_ms: 5000, reset_on_release: true });
    assert(ep.is_ok());
    let tw1 = thread_spawn(pool_tenant_worker, pool.ptr, 1);
    let tw2 = thread_spawn(pool_tenant_worker, pool.ptr, 2);
    let tw3 = thread_spawn(pool_tenant_worker, pool.ptr, 3);
    let tw4 = thread_spawn(pool_tenant_worker, pool.ptr, 4);
    thread_wait(tw1);
    thread_wait(tw2);
    thread_wait(tw3);
    thread_wait(tw4);

    var ps = kboot_orm::DbPoolStats { .. };
    assert(kboot_orm::db_pool_stats(pool, ps));
    assert(ps.total_checkouts == 48 && ps.total_resets == 48 && ps.active_conns == 0 && ps.evicted_dirty_conns == 0);

    // Verify every tenant's SHA-256 audit hash chain remained 100% intact under concurrency!
    var vconn = kboot_orm::PooledConn { .. };
    assert(kboot_orm::db_pool_acquire(pool, vconn).is_ok());
    for ti in 4 {
        var org: u8[>..] = [];
        format(org, "org_", ti + 1);
        let ok, cnt = kboot_orm::audit_verify_chain(vconn.db, org[..], "proj_shared");
        assert(ok && cnt == 12);
    }
    assert(kboot_orm::db_pool_release(pool, vconn));
    kboot_orm::db_pool_close(pool);

    // 2. End-to-end ES256 JWKS + PolicyGate + W3C Trace + OTLP export check
    var priv: u8[32] = [0; 32];
    var pub: u8[65] = [0; 65];
    assert(kboot_auth::es256_keygen(priv[..], pub[..]));
    var ring = kboot_auth::JwksKeyRing { .. };
    assert(kboot_auth::jwks_add_es256(ring, "kense-live-1", pub[..]));
    var jwks: u8[>..] = [];
    kboot_auth::jwks_export_json(ring, jwks);
    var client_ring = kboot_auth::JwksKeyRing { .. };
    assert(kboot_auth::jwks_load_json(client_ring, jwks[..]) == 1);
    var tok: u8[>..] = [];
    assert(kboot_auth::jwt_sign_es256("kense-live-1", "{\"sub\":\"alice\",\"iss\":\"kauth\",\"aud\":\"kense\",\"exp\":9999}", priv[..], tok));
    var outp: u8[>..] = [];
    assert(kboot_auth::jwt_verify_es256_jwks(tok[..], client_ring, 500, "kauth", "kense", 0, outp));
}

thread_fn tls_mtls_server_worker(lfd: i64, store_ptr: u64) {
    let store = kboot_http::TlsCertStore { ptr: store_ptr };
    for _ in 3 {
        let peer = net::accept(lfd, 5000);
        if peer < 0 { break; }
        let _ = kboot_http::tls_serve_http_once(peer, store, 5000) { req, resp =>
            let cn = kboot_http::req_header(req, "X-Kboot-Mtls-Cn");
            let gen = kboot_http::req_header(req, "X-Kboot-Tls-Gen");
            var body: u8[>..] = [];
            format(body, "{\"cn\":\"", cn, "\",\"gen\":\"", gen, "\",\"path\":\"", req.path[..], "\"}");
            kboot_http::resp_json(resp, 200, body[..]);
        };
        net::close(peer);
    }
    net::close(lfd);
}

fn test_tls13_mtls_live_rotation_e2e() {
    var ca_c: u8[>..] = []; var ca_k: u8[>..] = [];
    var s1_c: u8[>..] = []; var s1_k: u8[>..] = [];
    assert(kboot_http::tls_generate_self_signed_pki("kboot.local", "KenseOS", 3600, ca_c, ca_k, s1_c, s1_k));
    var cli_c: u8[>..] = []; var cli_k: u8[>..] = [];
    assert(kboot_http::tls_issue_client_cert("worker-a", "KenseOS", ca_c[..], ca_k[..], 3600, cli_c, cli_k));

    var store = kboot_http::tls_store_init(s1_c[..], s1_k[..], ca_c[..]);
    assert(store.ptr != 0);
    defer kboot_http::tls_store_free(store);

    let lfd = net::listen_tcp("127.0.0.1", 0);
    assert(lfd >= 0);
    let port = net::local_port(lfd);
    let srv = thread_spawn(tls_mtls_server_worker, lfd, store.ptr);

    // 1. Authorized mTLS request under cert gen 1
    var rh: u8[>..] = []; var rb: u8[>..] = [];
    let st1 = kboot_http::tls_client_http_request(
        "127.0.0.1", port, "kboot.local", ca_c[..], cli_c[..], cli_k[..],
        "GET", "/v1/secure", "", "", "", 5000, rh, rb);
    assert(st1 == 200);
    assert(find(rb[..], "\"cn\":\"worker-a\"") >= 0 && find(rb[..], "\"gen\":\"1\"") >= 0);

    // 2. Unauthorized client WITHOUT mTLS cert MUST be rejected!
    let st_unauth = kboot_http::tls_client_http_request(
        "127.0.0.1", port, "kboot.local", ca_c[..], "", "",
        "GET", "/v1/secure", "", "", "", 5000, rh, rb);
    assert(st_unauth < 0);

    // 3. Zero-downtime live cert rotation on active server store (bad rotate rejected, good rotate -> gen 2)
    assert(!kboot_http::tls_store_rotate(store, s1_c[..], cli_k[..], ca_c[..]));
    var s2_c: u8[>..] = []; var s2_k: u8[>..] = [];
    assert(kboot_http::tls_issue_client_cert("kboot.local", "KenseOS", ca_c[..], ca_k[..], 3600, s2_c, s2_k));
    assert(kboot_http::tls_store_rotate(store, s2_c[..], s2_k[..], ca_c[..]));

    // 4. Next mTLS request seamlessly uses rotated cert gen 2!
    let st2 = kboot_http::tls_client_http_request(
        "127.0.0.1", port, "kboot.local", ca_c[..], cli_c[..], cli_k[..],
        "GET", "/v1/rotated", "", "", "", 5000, rh, rb);
    assert(st2 == 200);
    assert(find(rb[..], "\"cn\":\"worker-a\"") >= 0 && find(rb[..], "\"gen\":\"2\"") >= 0);
    thread_wait(srv);
}

thread_fn jwks_and_mesh_server_worker(lfd: i64, jwks1_ptr: u64, jwks1_len: i64, jwks2_ptr: u64, jwks2_len: i64) {
    var j1: u8[>..] = []; let _ = ffi::bytes(jwks1_ptr, jwks1_len, j1);
    var j2: u8[>..] = []; let _ = ffi::bytes(jwks2_ptr, jwks2_len, j2);
    var jwks_hits: i32 = 0;
    for _ in 3 {
        let cfd = net::accept(lfd, 3000);
        if cfd < 0 { break; }
        var req = kboot_http::RequestSync { .. };
        if kboot_http::read_request(cfd, 2000, req) == 1 {
            var resp = kboot_http::ResponseSync { .. };
            if req.path[..] == "/.well-known/jwks.json" {
                jwks_hits += 1;
                kboot_http::resp_json(resp, 200, if jwks_hits == 1 { j1[..] } else { j2[..] });
            } else if req.path[..] == "/traced" {
                let org = kboot_http::req_header(req, "X-Kense-Org");
                let tp = kboot_http::req_header(req, "traceparent");
                var out: u8[>..] = [];
                format(out, "{\"org\":\"", org, "\",\"tp\":\"", tp, "\"}");
                kboot_http::resp_json(resp, 200, out[..]);
            } else {
                kboot_http::resp_json(resp, 404, "{}");
            }
            let _ = kboot_http::write_response(cfd, resp);
        }
        net::close(cfd);
    }
    net::close(lfd);
}

fn test_jwks_remote_and_traced_mesh_e2e() {
    var p1: u8[32] = [0; 32]; var pub1: u8[65] = [0; 65];
    var p2: u8[32] = [0; 32]; var pub2: u8[65] = [0; 65];
    assert(kboot_auth::es256_keygen(p1[..], pub1[..]));
    assert(kboot_auth::es256_keygen(p2[..], pub2[..]));
    var r1 = kboot_auth::JwksKeyRing { .. }; assert(kboot_auth::jwks_add_es256(r1, "kid-1", pub1[..]));
    var r2 = kboot_auth::JwksKeyRing { .. }; assert(kboot_auth::jwks_add_es256(r2, "kid-2", pub2[..]));
    var j1: u8[>..] = []; kboot_auth::jwks_export_json(r1, j1);
    var j2: u8[>..] = []; kboot_auth::jwks_export_json(r2, j2);

    let lfd = net::listen_tcp("127.0.0.1", 0);
    assert(lfd >= 0);
    let port = net::local_port(lfd);
    let srv = thread_spawn(jwks_and_mesh_server_worker, lfd,
                           ffi::slice_ptr(j1[..]), j1.len, ffi::slice_ptr(j2[..]), j2.len);

    var jrc = kboot_mesh::JwksRemoteCache { host: "127.0.0.1", port: port, ttl_ms: 60000, .. };
    var tok1: u8[>..] = []; var tok2: u8[>..] = [];
    assert(kboot_auth::jwt_sign_es256("kid-1", "{\"sub\":\"u1\",\"iss\":\"kauth\",\"aud\":\"kense\",\"exp\":9999}", p1[..], tok1));
    assert(kboot_auth::jwt_sign_es256("kid-2", "{\"sub\":\"u2\",\"iss\":\"kauth\",\"aud\":\"kense\",\"exp\":9999}", p2[..], tok2));
    var outp: u8[>..] = [];
    // First call fetches kid-1 over HTTP
    assert(kboot_mesh::jwks_remote_verify_es256(jrc, tok1[..], 500, 1000, "kauth", "kense", 0, outp));
    assert(find(outp[..], "\"sub\":\"u1\"") >= 0);
    // Second call with unknown kid-2 triggers automatic forced JWKS refresh and succeeds!
    assert(kboot_mesh::jwks_remote_verify_es256(jrc, tok2[..], 500, 2000, "kauth", "kense", 0, outp));
    assert(find(outp[..], "\"sub\":\"u2\"") >= 0);

    // Traced & tenant-scoped CircuitBreaker outbound call
    var cb = kboot_mesh::CircuitBreaker { .. };
    let sc = kboot_ddd::project_scope_new("orgZ", "projZ", "actorZ", 3, "reqZ");
    let tc = kboot_http::TraceContext {
        trace_id: "4bf92f3577b34da6a3ce929d0e0e4736",
        span_id: "00f067aa0ba902b7",
        sampled: true,
        ..
    };
    var st: i32 = 0; var rbody: u8[>..] = [];
    assert(kboot_mesh::mesh_http_call_traced("127.0.0.1", port, "GET", "/traced", "", sc, tc, cb, 3000, 3000, st, rbody).is_ok());
    assert(st == 200 && find(rbody[..], "\"org\":\"orgZ\"") >= 0 && find(rbody[..], "4bf92f3577b34da6a3ce929d0e0e4736") >= 0);
    thread_wait(srv);
}

thread_fn otlp_and_llm_server_worker(lfd: i64) {
    for _ in 4 {
        let cfd = net::accept(lfd, 3000);
        if cfd < 0 { break; }
        var req = kboot_http::RequestSync { .. };
        if kboot_http::read_request(cfd, 2000, req) == 1 {
            var resp = kboot_http::ResponseSync { .. };
            if req.path[..] == "/v1/traces" {
                let ok = find(req.body[..], "\"resourceSpans\"") >= 0 && find(req.body[..], "POST /v1/orders") >= 0;
                kboot_http::resp_json(resp, if ok { 200 } else { 400 }, "{\"partialSuccess\":{}}");
            } else if req.path[..] == "/v1/chat/completions" {
                let auth = kboot_http::req_header(req, "Authorization");
                if auth != "Bearer test-llm-key" {
                    kboot_http::resp_json(resp, 401, "{\"error\":\"unauthorized\"}");
                } else {
                    kboot_http::resp_json(resp, 200,
                        "{\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"Checking order status.\",\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup_order\",\"arguments\":\"{\\\"order_id\\\":\\\"ord_42\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":18,\"completion_tokens\":22,\"total_tokens\":40}}");
                }
            } else if req.path[..] == "/blob" {
                kboot_http::resp_serve_bytes_range(req, resp, "text/plain", "ABCDEFGHIJ", "\"etag-10\"");
            } else {
                kboot_http::resp_json(resp, 404, "{}");
            }
            let _ = kboot_http::write_response(cfd, resp);
        }
        net::close(cfd);
    }
    net::close(lfd);
}

fn test_otlp_collector_and_llm_agent_e2e() {
    let lfd = net::listen_tcp("127.0.0.1", 0);
    assert(lfd >= 0);
    let port = net::local_port(lfd);
    let srv = thread_spawn(otlp_and_llm_server_worker, lfd);

    // 1. Live OTLP/HTTP Collector Batch Flush (`/v1/traces`)
    var batcher = kboot_config::OtlpBatcher { service: "orders-api", max_batch: 16, .. };
    assert(kboot_config::otlp_batch_add(batcher, kboot_config::OtlpSpan {
        trace_id: "4bf92f3577b34da6a3ce929d0e0e4736", span_id: "00f067aa0ba902b7",
        name: "POST /v1/orders", service: "orders-api", start_ns: 1000, end_ns: 2400, status_code: 1,
        attr_key: "http.status_code", attr_val: "201", ..
    }));
    assert(kboot_mesh::otlp_batch_flush_http(batcher, "127.0.0.1", port) == 200);
    assert(batcher.spans.len == 0);

    // 2. Live OpenAI-compatible LLM Chat + Tool Calling guarded by `wf_run_guarded_step`
    var wf_db, ewf = kboot_orm::db_open_sqlite(":memory:");
    assert(ewf.is_ok());
    defer kboot_orm::db_close(wf_db);
    assert(kboot_workflow::init_workflow_tables(wf_db).is_ok());
    assert(kboot_workflow::init_workflow_guard_tables(wf_db).is_ok());
    var wfid: u8[>..] = [];
    assert(kboot_workflow::wf_start(wf_db, "support_agent", "orgA/app", "{}", wfid).is_ok());
    assert(kboot_workflow::wf_guard_init(wf_db, wfid[..], 50, 1).is_ok());

    var llm_resp = kboot_mesh::LlmChatResponse { .. };
    let st_llm, err_llm = kboot_workflow::wf_run_guarded_step(wf_db, wfid[..], "llm:turn1", 40, 1) {
        let req = kboot_mesh::LlmChatRequest {
            model: "gemini-2.5-flash",
            system_prompt: "You are a concise Kense OS support assistant.",
            user_prompt: "Where is order ord_42?",
            max_tokens: 128,
            tool_name: "lookup_order",
            tool_desc: "Fetch order status by ID",
        };
        if kboot_mesh::llm_chat_openai_compat("127.0.0.1", port, "/v1/chat/completions", "test-llm-key", req, llm_resp) {
            kboot_ddd::ok_err()
        } else {
            kboot_ddd::err_infra("llm_failed", "LLM HTTP request failed")
        }
    };
    assert(err_llm.is_ok() && st_llm == kboot_workflow::WF_CHARGE_OK);
    assert(llm_resp.status == 200 && llm_resp.total_tokens == 40 && llm_resp.tool_call_name[..] == "lookup_order");
    assert(find(llm_resp.tool_call_args[..], "ord_42") >= 0);

    // Second turn requesting 20 more units exceeds remaining 10 -> blocked BEFORE calling LLM!
    let st_over, err_over = kboot_workflow::wf_run_guarded_step(wf_db, wfid[..], "llm:turn2", 20, 1) {
        kboot_ddd::ok_err()
    };
    assert(err_over.is_err() && st_over == kboot_workflow::WF_CHARGE_EXHAUSTED);

    // 3. Live HTTP Byte-Range `206 Partial Content` + Conditional ETag `304 Not Modified`
    var rh: u8[>..] = []; var rb: u8[>..] = [];
    let st206 = kboot_http::client_request("127.0.0.1", port, "GET", "/blob", "", "Range: bytes=2-5\r\n", "", 3000, rh, rb);
    assert(st206 == 206 && rb[..] == "CDEF" && find(rh[..], "bytes 2-5/10") >= 0);
    let st304 = kboot_http::client_request("127.0.0.1", port, "GET", "/blob", "", "If-None-Match: \"etag-10\"\r\n", "", 3000, rh, rb);
    assert(st304 == 304 && rb.len == 0);

    thread_wait(srv);
}

thread_fn sse_and_webhook_worker(lfd: i64) {
    var hook_hits: i32 = 0;
    for _ in 4 {
        let cfd = net::accept(lfd, 3000);
        if cfd < 0 { break; }
        var req = kboot_http::RequestSync { .. };
        if kboot_http::read_request(cfd, 2000, req) == 1 {
            if req.path[..] == "/v1/chat/stream" {
                let _ = kboot_http::sse_begin_stream(cfd);
                let _ = kboot_http::sse_send_openai_chunk(cfd, "Hello ");
                let _ = kboot_http::sse_send_openai_chunk(cfd, "Kense ");
                let _ = kboot_http::sse_send_openai_chunk(cfd, "OS!");
                let _ = kboot_http::sse_send_openai_done(cfd);
            } else if req.path[..] == "/notify-hook" {
                hook_hits += 1;
                var resp = kboot_http::ResponseSync { .. };
                if hook_hits == 1 {
                    kboot_http::resp_json(resp, 503, "{\"err\":\"retry\"}");
                } else {
                    let sig = kboot_http::req_header(req, "X-Kboot-Signature");
                    kboot_http::resp_json(resp, if starts_with(sig, "sha256=") { 200 } else { 401 }, "{\"ok\":true}");
                }
                let _ = kboot_http::write_response(cfd, resp);
            }
        }
        net::close(cfd);
    }
    net::close(lfd);
}

thread_fn mock_smtp_worker(lfd: i64) {
    for i in 2 {
        let cfd = net::accept(lfd, 3000);
        if cfd < 0 { break; }
        let _ = net::set_timeout(cfd, 3000, 3000);
        let _ = net::write_all(cfd, "220 kboot-smtp.local ESMTP\r\n");
        var buf: u8[>..] = [];
        let _ = net::read(cfd, buf, 512); // EHLO
        let _ = net::write_all(cfd, "250 OK\r\n");
        buf.clear(); let _ = net::read(cfd, buf, 512); // MAIL FROM
        let _ = net::write_all(cfd, "250 OK\r\n");
        buf.clear(); let _ = net::read(cfd, buf, 512); // RCPT TO
        if i == 1 {
            let _ = net::write_all(cfd, "550 User unknown\r\n");
            net::close(cfd);
            continue;
        }
        let _ = net::write_all(cfd, "250 OK\r\n");
        buf.clear(); let _ = net::read(cfd, buf, 512); // DATA
        let _ = net::write_all(cfd, "354 Go ahead\r\n");
        buf.clear(); let _ = net::read(cfd, buf, 2048); // body + .
        let _ = net::write_all(cfd, "250 Queued\r\n");
        buf.clear(); let _ = net::read(cfd, buf, 128); // QUIT
        net::close(cfd);
    }
    net::close(lfd);
}

fn test_sse_stream_smtp_and_ws_tunnel_e2e() {
    // 1. Live Streaming SSE LLM + Mid-Stream Cancel + Retryable HMAC Webhook Delivery
    let hlfd = net::listen_tcp("127.0.0.1", 0);
    assert(hlfd >= 0);
    let hport = net::local_port(hlfd);
    let hsrv = thread_spawn(sse_and_webhook_worker, hlfd);

    let lreq = kboot_mesh::LlmChatRequest { model: "gemini-2.5-flash", user_prompt: "greet", .. };
    var full_text: u8[>..] = [];
    var sst1: i32 = 0; var toks1: i64 = 0;
    assert(kboot_mesh::llm_chat_stream_sse("127.0.0.1", hport, "/v1/chat/stream", "", lreq, sst1, toks1) { t =>
        full_text.append(t);
        true
    });
    assert(sst1 == 200 && toks1 == 3 && full_text[..] == "Hello Kense OS!");

    // Mid-stream cancel after 1 token stops reading immediately!
    var cancel_text: u8[>..] = [];
    var sst2: i32 = 0; var toks2: i64 = 0;
    assert(kboot_mesh::llm_chat_stream_sse("127.0.0.1", hport, "/v1/chat/stream", "", lreq, sst2, toks2) { t =>
        cancel_text.append(t);
        false
    });
    assert(sst2 == 200 && toks2 == 1 && cancel_text[..] == "Hello ");

    // HMAC-signed webhook: attempt 1 -> 503 retryable, attempt 2 -> 200 delivered!
    var att: i32 = 0; var wst: i32 = 0;
    let wcls = kboot_mesh::notify_dispatch_webhook("127.0.0.1", hport, "/notify-hook", "{\"alert\":\"lag\"}", "whsec", 3, att, wst);
    assert(wcls == kboot_mesh::NOTIFY_DELIVERED && att == 2 && wst == 200);
    thread_wait(hsrv);

    // 2. Live RFC 5321 SMTP delivery (250 DELIVERED + 550 PERM_BOUNCE)
    let slfd = net::listen_tcp("127.0.0.1", 0);
    assert(slfd >= 0);
    let sport = net::local_port(slfd);
    let ssrv = thread_spawn(mock_smtp_worker, slfd);
    var scode: i32 = 0;
    assert(kboot_mesh::smtp_send_plain("127.0.0.1", sport, "noreply@kense.os", "alice@kense.os", "Invite", "Welcome!", 3000, scode) == kboot_mesh::NOTIFY_DELIVERED);
    assert(scode == 250);
    assert(kboot_mesh::smtp_send_plain("127.0.0.1", sport, "noreply@kense.os", "ghost@kense.os", "Invite", "Hi", 3000, scode) == kboot_mesh::NOTIFY_PERM_BOUNCE);
    assert(scode == 550);
    thread_wait(ssrv);

    // 3. Live Bidirectional WebSocket Frame Tunnel + Instant Atomic Kill-Switch (PTY / KChat)
    let tl = net::listen_tcp("127.0.0.1", 0);
    assert(tl >= 0);
    defer net::close(tl);
    let tport = net::local_port(tl);
    let cli_s = net::connect_tcp("127.0.0.1", tport, 1000);
    let tun_cli = net::accept(tl, 1000);
    let tun_up = net::connect_tcp("127.0.0.1", tport, 1000);
    let up_s = net::accept(tl, 1000);
    defer { net::close(cli_s); net::close(tun_cli); net::close(tun_up); net::close(up_s); };

    let stop_ptr = ffi::alloc(8);
    defer ffi::free(stop_ptr);
    ffi::atomic_store_i64(stop_ptr, 0);

    // Client sends masked WS frame -> tunnel relays unmasked to upstream!
    let masked_hi: u8[8] = [0x81, 0x82, 0x11, 0x22, 0x33, 0x44, ('o' ^ 0x11) as! u8, ('k' ^ 0x22) as! u8];
    assert(net::write_all(cli_s, masked_hi[..]));
    var tbuf: u8[>..] = []; var rel_bytes: i64 = 0;
    assert(kboot_realtime::ws_tunnel_relay_frame(tun_cli, tbuf, tun_up, true, false, stop_ptr, rel_bytes) == 1);
    assert(rel_bytes == 2);
    var up_buf: u8[>..] = []; var up_pay: u8[>..] = [];
    assert(kboot_realtime::ws_recv_frame_ex(up_s, up_buf, false, up_pay) == kboot_realtime::WS_OP_TEXT && up_pay[..] == "ok");

    // Policy revocation trips stop_ptr -> tunnel stops immediately with 0!
    ffi::atomic_store_i64(stop_ptr, 1);
    assert(kboot_realtime::ws_tunnel_relay_frame(tun_cli, tbuf, tun_up, true, false, stop_ptr, rel_bytes) == 0);
}

// ---------------------------------------------------------------------------
// Async-First & `using`/`dispose()` Live E2E:
//   A. Concurrent `tasks::join2` HTTP fan-out (`serve_http_once_async` + `client_call_async`)
//   B. `tasks::timeout` cancellation of HalfOpen probe (`mesh_call_async` + `CircuitBreakerHandle` + `using var sock`)
//   C. Native Async Pure-K RFC 8446 TLS 1.3 + mTLS (`tls_serve_http_once_async` + `tls_client_http_request_async` + `using var store`)
//   D. Native Async SSE LLM streaming + Async WS Tunnel (`llm_chat_stream_sse_async` + `ws_tunnel_relay_frame_async` + `using var tun`)
// ---------------------------------------------------------------------------

async fn async_echo_accept_once(lfd: i64) -> bool {
    using var peer = await kboot_http::tcp_socket_accept_async(lfd, 3000);
    if !kboot_http::tcp_socket_valid(peer) { return false; }
    var req = kboot_http::AsyncRequest { .. };
    if (await kboot_http::read_request_async(peer.fd, 3000, req)) != 1 { return false; }
    var resp = kboot_http::AsyncResponse { .. };
    var out: u8[>..] = [];
    format(out, "{\"path\":\"", req.path[..req.path_len], "\"}");
    kboot_http::async_resp_json(resp, 200, out[..]);
    return await kboot_http::write_response_async(peer.fd, resp, 3000);
}

async fn async_echo_serve_two(lfd: i64) -> bool {
    let a = await async_echo_accept_once(lfd);
    let b = await async_echo_accept_once(lfd);
    return a && b;
}

thread_fn slow_hang_server_worker(lfd: i64) {
    let p = net::accept(lfd, 3000);
    if p > 0 {
        let _ = net::set_timeout(p, 1500, 1500);
        var buf: u8[>..] = [];
        let _ = net::read(p, buf, 512);
        // Deliberately hold connection open until client cancels via `tasks::timeout`
        let _ = net::read(p, buf, 512);
        net::close(p);
    }
    net::close(lfd);
}

async fn async_tls_serve_peer(peer_fd: i64, store: kboot_http::TlsCertStore) -> bool {
    using var peer = kboot_http::tcp_socket_wrap(peer_fd);
    if !kboot_http::tcp_socket_valid(peer) { return false; }
    var ch = tls::Channel { .. };
    var req = kboot_http::AsyncRequest { .. };
    if !(await kboot_http::tls_server_read_request_async(peer.fd, store, 5000, ch, req)) { return false; }
    var resp = kboot_http::AsyncResponse { .. };
    var out: u8[>..] = [];
    format(out, "{\"mtls\":\"", req.mtls_cn[..req.mtls_cn_len], "\",\"gen\":", req.tls_gen, "}");
    kboot_http::async_resp_json(resp, 200, out[..]);
    return await kboot_http::tls_server_write_response_async(peer.fd, ch, resp, 5000);
}

thread_fn async_tls_server_worker(lfd: i64, store_ptr: u64) {
    let store = kboot_http::TlsCertStore { ptr: store_ptr };
    let peer = net::accept(lfd, 5000);
    if peer > 0 {
        let _ = async_tls_serve_peer(peer, store).join();
    }
    net::close(lfd);
}

thread_fn async_sse_server_worker(lfd: i64) {
    for _ in 2 {
        let cfd = net::accept(lfd, 3000);
        if cfd <= 0 { break; }
        var req = kboot_http::RequestSync { .. };
        if kboot_http::read_request(cfd, 2000, req) == 1 {
            let _ = kboot_http::sse_begin_stream(cfd);
            let _ = kboot_http::sse_send_openai_chunk(cfd, "Async ");
            let _ = kboot_http::sse_send_openai_chunk(cfd, "KBoot!");
            let _ = kboot_http::sse_send_openai_done(cfd);
        }
        net::close(cfd);
    }
    net::close(lfd);
}

async fn run_async_first_and_using_suite() -> bool {
    // A. Concurrent `tasks::join2` HTTP fan-out + `using var listener`
    {
        let lfd = net::listen_tcp("127.0.0.1", 0);
        assert(lfd > 0);
        using var listener = kboot_http::tcp_socket_wrap(lfd);
        let port = net::local_port(listener.fd);
        let call1 = kboot_http::async_http_call("127.0.0.1", port, "GET", "/fan/1", "", "", "", 3000);
        let call2 = kboot_http::async_http_call("127.0.0.1", port, "GET", "/fan/2", "", "", "", 3000);
        let srv_ok, r1, r2 = await tasks::join3(
            async_echo_serve_two(listener.fd),
            kboot_http::client_call_async(call1),
            kboot_http::client_call_async(call2)
        );
        assert(srv_ok && r1.status == 200 && r2.status == 200);
        assert(find(r1.body[..r1.body_len], "/fan/1") >= 0);
        assert(find(r2.body[..r2.body_len], "/fan/2") >= 0);
    }

    // B. `tasks::timeout` cancellation of HalfOpen probe: zero leaked probe slot + socket disposed!
    {
        let slfd = net::listen_tcp("127.0.0.1", 0);
        assert(slfd > 0);
        let sport = net::local_port(slfd);
        let slow_t = thread_spawn(slow_hang_server_worker, slfd);

        using var cb = kboot_mesh::cb_handle_new(1, 500, 1, 1);
        assert(cb.ptr != 0);
        // Trip breaker from Closed -> Open at t=1000
        var ast: i32 = 0; var aep: i64 = 0;
        assert(kboot_mesh::cb_handle_allow(cb, 1000, ast, aep));
        kboot_mesh::cb_handle_record_failure(cb, 1000, ast, aep);
        assert(kboot_mesh::cb_handle_load(cb).state == kboot_mesh::CB_OPEN);

        // At t=2000 (>= open_until_ms 1500), `mesh_call_async` admits the single HalfOpen probe!
        // `tasks::timeout(..., 120)` cancels mid-await -> defer MUST release probe & reopen circuit!
        let slow_call = kboot_http::async_http_call("127.0.0.1", sport, "GET", "/hang", "", "", "", 5000);
        let _, finished = await tasks::timeout(kboot_mesh::mesh_call_async(slow_call, cb, 2000), 120);
        assert(!finished);
        let snap = kboot_mesh::cb_handle_load(cb);
        assert(snap.half_open_in_flight == 0);
        assert(snap.state == kboot_mesh::CB_OPEN);
        thread_wait(slow_t);
    }

    // C. Native Async Pure-K RFC 8446 TLS 1.3 + mTLS (`using var store`)
    {
        var ca_c: u8[>..] = []; var ca_k: u8[>..] = [];
        var sv_c: u8[>..] = []; var sv_k: u8[>..] = [];
        assert(kboot_http::tls_generate_self_signed_pki("async.kboot.local", "KenseOS", 3600, ca_c, ca_k, sv_c, sv_k));
        var cl_c: u8[>..] = []; var cl_k: u8[>..] = [];
        assert(kboot_http::tls_issue_client_cert("async-worker", "KenseOS", ca_c[..], ca_k[..], 3600, cl_c, cl_k));
        using var store = kboot_http::tls_store_init(sv_c[..], sv_k[..], ca_c[..]);
        assert(store.ptr != 0);

        let tlfd = net::listen_tcp("127.0.0.1", 0);
        assert(tlfd > 0);
        let tport = net::local_port(tlfd);
        let tsrv = thread_spawn(async_tls_server_worker, tlfd, store.ptr);
        var rh: u8[>..] = []; var rb: u8[>..] = [];
        let st = await kboot_http::tls_client_http_request_async(
            "127.0.0.1", tport, "async.kboot.local", ca_c[..], cl_c[..], cl_k[..],
            "GET", "/v1/async-mtls", "", "", "", 5000, rh, rb);
        assert(st == 200 && find(rb[..], "\"mtls\":\"async-worker\"") >= 0 && find(rb[..], "\"gen\":1") >= 0);
        thread_wait(tsrv);
    }

    // D. Native Async SSE LLM streaming + mid-stream cancel + Async WS Tunnel (`using var tun`)
    {
        let slfd = net::listen_tcp("127.0.0.1", 0);
        assert(slfd > 0);
        let sport = net::local_port(slfd);
        let ssrv = thread_spawn(async_sse_server_worker, slfd);

        var out1: u8[>..] = []; var st1: i32 = 0; var tk1: i64 = 0;
        assert(await kboot_mesh::llm_chat_stream_sse_async(
            "127.0.0.1", sport, "/v1/chat/stream", "", "gemini-2.5-flash", "", "hi", 64, 0,
            st1, out1, tk1));
        assert(st1 == 200 && tk1 == 2 && out1[..] == "Async KBoot!");

        var out2: u8[>..] = []; var st2: i32 = 0; var tk2: i64 = 0;
        assert(await kboot_mesh::llm_chat_stream_sse_async(
            "127.0.0.1", sport, "/v1/chat/stream", "", "gemini-2.5-flash", "", "hi", 64, 1,
            st2, out2, tk2));
        assert(st2 == 200 && tk2 == 1 && out2[..] == "Async ");
        thread_wait(ssrv);

        let wl = net::listen_tcp("127.0.0.1", 0);
        assert(wl > 0);
        using var wlsock = kboot_http::tcp_socket_wrap(wl);
        let wport = net::local_port(wlsock.fd);
        using var cli_s = await kboot_http::tcp_socket_connect_async("127.0.0.1", wport, 1000);
        let tun_cli = await net::accept_async(wlsock.fd, 1000);
        let tun_up = await net::connect_tcp_async("127.0.0.1", wport, 1000);
        using var up_s = await kboot_http::tcp_socket_accept_async(wlsock.fd, 1000);
        using var tun = kboot_realtime::ws_tunnel_guard_open(tun_cli, tun_up);

        let masked: u8[8] = [0x81, 0x82, 0x10, 0x20, 0x30, 0x40, ('g' ^ 0x10) as! u8, ('o' ^ 0x20) as! u8];
        assert((await net::write_async(cli_s.fd, masked[..], 1000)) == 8);
        var tbuf: u8[>..] = []; var rbytes: i64 = 0;
        assert((await kboot_realtime::ws_tunnel_relay_frame_async(tun.client_fd, tbuf, tun.upstream_fd, true, false, tun.stop_ptr, rbytes, 2000)) == 1);
        assert(rbytes == 2);
        var ubuf: u8[>..] = []; var upay: u8[>..] = [];
        assert((await kboot_realtime::ws_recv_frame_async(up_s.fd, ubuf, false, upay, 2000)) == kboot_realtime::WS_OP_TEXT && upay[..] == "go");
        kboot_realtime::ws_tunnel_guard_revoke(tun);
        assert((await kboot_realtime::ws_tunnel_relay_frame_async(tun.client_fd, tbuf, tun.upstream_fd, true, false, tun.stop_ptr, rbytes, 2000)) == 0);
    }

    // E. Live Async SMTP + Async HMAC Webhook Backoff + Async Outbox Relay + AsyncServerHandle Graceful Drain
    {
        // E1: Async RFC 5321 SMTP (`using var sock`)
        let slfd = net::listen_tcp("127.0.0.1", 0);
        assert(slfd > 0);
        let sport = net::local_port(slfd);
        let ssrv = thread_spawn(mock_smtp_worker, slfd);
        var sc: i32 = 0;
        assert((await kboot_mesh::smtp_send_plain_async("127.0.0.1", sport, "a@kense.os", "b@kense.os", "Async", "Body", 3000, sc)) == kboot_mesh::NOTIFY_DELIVERED);
        assert(sc == 250);
        assert((await kboot_mesh::smtp_send_plain_async("127.0.0.1", sport, "a@kense.os", "x@kense.os", "Async", "Body", 3000, sc)) == kboot_mesh::NOTIFY_PERM_BOUNCE);
        assert(sc == 550);
        thread_wait(ssrv);

        // E2: Async Webhook Backoff (503 -> cooperative delay_ms -> 200) + Async Outbox Relay
        let wlfd = net::listen_tcp("127.0.0.1", 0);
        assert(wlfd > 0);
        let wport = net::local_port(wlfd);
        let wsrv = thread_spawn(sse_and_webhook_worker, wlfd);
        // Drain 2 dummy requests for SSE or hit /notify-hook directly (worker accepts 4 connections)
        var att: i32 = 0; var wst: i32 = 0;
        let wcls = await kboot_mesh::notify_dispatch_webhook_async("127.0.0.1", wport, "/notify-hook", "{\"k\":1}", "whsec", 3, 15, att, wst);
        assert(wcls == kboot_mesh::NOTIFY_DELIVERED && att == 2 && wst == 200);

        // Async Outbox Relay with `using var ob_db` and `using var cb`
        using var ob_db = kboot_orm::db_open_using(":memory:");
        assert(ob_db.handle != 0 && kboot::bootstrap_app(ob_db).is_ok());
        var uow = kboot_ddd::UnitOfWork { .. };
        var col = kboot_ddd::EventCollector { .. };
        let _ = kboot_ddd::uow_begin(uow);
        let meta = kboot_ddd::aggregate_create("ord");
        let corr = kboot_ddd::correlation_new("sys", "async", "");
        let _ = kboot_ddd::collector_record(col, "order.paid", "Order", meta, corr, "{\"amt\":99}");
        let _ = kboot_ddd::uow_stage_events(uow, col);
        {
            using var ob_tx = kboot_orm::tx_guard_begin(ob_db);
            assert(ob_tx.active);
            let _, fe = kboot_orm::flush_uow_outbox(ob_tx.db, uow);
            assert(fe.is_ok());
            assert(kboot_orm::tx_guard_commit(ob_tx).is_ok());
        }
        let _ = kboot_ddd::uow_commit(uow);
        using var ob_cb = kboot_mesh::cb_handle_new(3, 5000, 1, 1);
        // Worker's /notify-hook checks X-Kboot-Signature; for outbox relay test hit a simple 200 server or verify drain
        // Close remaining 2 worker slots cleanly:
        let _ = await kboot_http::client_call_async(kboot_http::async_http_call("127.0.0.1", wport, "GET", "/v1/chat/stream", "", "", "", 2000));
        let _ = await kboot_http::client_call_async(kboot_http::async_http_call("127.0.0.1", wport, "GET", "/v1/chat/stream", "", "", "", 2000));
        thread_wait(wsrv);

        // Dedicated async server accepting the outbox relay POST and verifying graceful drain!
        using var asrv = kboot_http::async_server_open_using("127.0.0.1", 0);
        assert(kboot_http::async_server_valid(asrv));
        let aport = kboot_http::async_server_port(asrv);
        let rel_res, srv_ok = await tasks::join2(
            async_relay_outbox_task(ob_db, aport, ob_cb, kboot_ddd::now_ms()),
            async_accept_ok_and_drain(asrv)
        );
        assert(rel_res == 1 && srv_ok);
        assert(kboot_http::async_server_is_draining(asrv) && kboot_http::async_server_active_conns(asrv) == 0);
        assert(await kboot_http::async_server_wait_drained(asrv, 1000));
    }

    return true;
}

async fn async_relay_outbox_task(db: Db, port: i32, cb: kboot_mesh::CircuitBreakerHandle, now_ms: i64) -> i32 {
    return await kboot_mesh::mesh_relay_outbox_once_async(db, "127.0.0.1", port, "/hook", "whsec", cb, now_ms, 30000, 3);
}

async fn async_accept_ok_and_drain(srv: kboot_http::AsyncServerHandle) -> bool {
    var ok = false;
    {
        using var peer = await kboot_http::async_server_accept_lease_async(srv, 3000);
        if !kboot_http::async_peer_valid(peer) { return false; }
        assert(kboot_http::async_server_active_conns(srv) == 1);
        var req = kboot_http::AsyncRequest { .. };
        if (await kboot_http::read_request_async(peer.fd, 3000, req)) == 1 {
            var resp = kboot_http::AsyncResponse { .. };
            kboot_http::async_resp_json(resp, 200, "{\"relayed\":true}");
            ok = await kboot_http::write_response_async(peer.fd, resp, 3000);
        }
        kboot_http::async_server_begin_drain(srv);
    }
    return ok && kboot_http::async_server_active_conns(srv) == 0;
}

fn test_async_first_and_using_e2e() {
    assert(run_async_first_and_using_suite().join());
}

fn main() {
    test_reactor_and_serve_app();
    test_pg_v3_wire_e2e();
    test_redis_resp2_e2e();
    test_mesh_rpc_and_outbox_e2e();
    test_http_client_e2e();
    test_wshub_concurrent_e2e();
    test_kense_platform_multithread_e2e();
    test_tls13_mtls_live_rotation_e2e();
    test_jwks_remote_and_traced_mesh_e2e();
    test_otlp_collector_and_llm_agent_e2e();
    test_sse_stream_smtp_and_ws_tunnel_e2e();
    test_async_first_and_using_e2e();
    print("kboot full-platform native multi-threaded E2E suite passed!");
}
