// KBoot v0.8.0 Comprehensive 6-Dimension Benchmark & Live HTTP Load-Test Harness.
// Usage:
//   ./bench_kboot                          -> runs all 16 micro & storage benchmarks
//   ./bench_kboot --serve PORT [--workers N] -> starts live HTTP/1.1 Keep-Alive + Pipelining server

import std;
import os;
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

struct BenchInput {
    @kboot_validation::Required
    @kboot_validation::Email
    email: u8[..127] = "",

    @kboot_validation::Required
    @kboot_validation::Slug
    slug: u8[..63] = "",

    @kboot_validation::Required
    @kboot_validation::PublicUrl
    webhook: u8[..255] = "",

    @kboot_validation::Range(1, 1000)
    quota: i64 = 100,
}

let BENCH_JWT_SECRET = "kboot-benchmark-jwt-secret-key-2026";

fn print_metric(name: const u8[:], ops: i64, elapsed_ns: i64, unit: const u8[:]) {
    let ms = elapsed_ns / 1000000;
    let us = elapsed_ns / 1000;
    let rate = if elapsed_ns > 0 { (ops * 1000000000) / elapsed_ns } else { 0 };
    var line: u8[>..] = [];
    format(line, "BENCH ", name, ": ops=", ops, " elapsed_ms=", ms, " elapsed_us=", us, " rate=", rate, " ", unit, "\n");
    print(line[..]);
}

fn handle_bench_req(rt: u64, db: kboot_orm::Db&, req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&,
                    claims_buf: u8[>..]&, slug_buf: u8[>..]&, bag: kboot_validation::ValidationBag&) {
    let rid = kboot_http::rt_match(rt, req);
    if rid == 1 {
        kboot_http::resp_json(resp, 200, "{\"ok\":true}");
        return;
    }
    if rid >= 2 && db.handle == 0 {
        init_bench_db(db);
    }
    if rid == 2 {
        let id_s = kboot_http::req_param(req, "id");
        let id_v, ok = parse_int(id_s, 10);
        if !ok {
            kboot_http::resp_json(resp, 400, "{\"error\":\"bad_id\"}");
            return;
        }
        resp.status = 200;
        resp.content_type = "application/json; charset=utf-8";
        resp.body.clear();
        if kboot_orm::db_query_row_json_i64(db, "SELECT id, slug, name FROM items WHERE id = ? LIMIT 1", id_v, resp.body) {
            resp.handled = true;
        } else {
            kboot_http::resp_json(resp, 404, "{\"error\":\"not_found\"}");
        }
        return;
    }
    if rid == 3 {
        resp.status = 200;
        resp.content_type = "application/json; charset=utf-8";
        resp.body.clear();
        let _ = kboot_orm::db_query_rows_json(db, "SELECT id, slug, name FROM items ORDER BY id ASC LIMIT 100", resp.body);
        resp.handled = true;
        return;
    }
    if rid == 4 {
        // Full-stack POST /api/orders: Bearer HS256 JWT verify + JSON parse + Struct validation + SQLite SELECT + JSON response
        let tok = kboot_http::req_bearer(req);
        claims_buf.clear();
        if tok.len == 0 || !kboot_auth::jwt_verify_hs256(tok, BENCH_JWT_SECRET, 1700000000, claims_buf) {
            kboot_http::resp_json(resp, 401, "{\"error\":\"unauthorized\"}");
            return;
        }
        var inp = BenchInput { .. };
        if !kboot_validation::from_json(req.body[..], inp) {
            kboot_http::resp_json(resp, 400, "{\"error\":\"bad_json\"}");
            return;
        }
        kboot_validation::bag_clear(bag);
        if !kboot_validation::validate(inp, bag) {
            kboot_http::resp_json(resp, 422, "{\"error\":\"validation\"}");
            return;
        }
        let item_id = if (inp.quota % 100) > 0 { inp.quota % 100 } else { 1 };
        slug_buf.clear();
        let _ = kboot_orm::db_query_text_i64(db, "SELECT slug FROM items WHERE id = ? LIMIT 1", item_id, 0, slug_buf);
        resp.status = 200;
        resp.content_type = "application/json; charset=utf-8";
        resp.body.clear();
        resp.body.append("{\"ok\":true,\"item_id\":");
        json::format_int(resp.body, item_id);
        resp.body.append(",\"slug\":");
        json::format_string(resp.body, slug_buf[..]);
        resp.body.append(",\"quota\":");
        json::format_int(resp.body, inp.quota);
        resp.body.push('}');
        resp.handled = true;
        return;
    }
}

fn init_bench_db(db: kboot_orm::Db&) {
    var d, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    let _ = kboot_orm::db_exec(d, "CREATE TABLE items (id INTEGER PRIMARY KEY, slug TEXT, name TEXT);");
    let _ = kboot_orm::db_begin(d);
    for i in 100 {
        let ins, _ = kboot_orm::db_prepare(d, "INSERT INTO items (id, slug, name) VALUES (?, ?, ?)");
        let _ = kboot_orm::sqlite_bind_int(ins, 1, i + 1);
        var sl: u8[>..] = []; format(sl, "item-", i + 1);
        var nm: u8[>..] = []; format(nm, "Item ", i + 1);
        let _ = kboot_orm::sqlite_bind_text(ins, 2, sl[..]);
        let _ = kboot_orm::sqlite_bind_text(ins, 3, nm[..]);
        let _ = kboot_orm::sqlite_step(ins);
        kboot_orm::sqlite_finalize(ins);
    }
    let _ = kboot_orm::db_commit(d);
    db = d;
}

fn run_bench_worker(lfd: i64, pool: u64, wid: i32, port: i32) {
    var app = kboot::configure("KBoot-Bench", "0.9.0");
    app.host = "127.0.0.1";
    app.port = port;
    app.cors_origins = "*";

    let rt = kboot_http::rt_create();
    defer kboot_http::rt_free(rt);
    assert(kboot_http::rt_add(rt, "GET", "/ping", 1));
    assert(kboot_http::rt_add(rt, "GET", "/db/items/{id}", 2));
    assert(kboot_http::rt_add(rt, "GET", "/db/items", 3));
    assert(kboot_http::rt_add(rt, "POST", "/api/orders", 4));

    // Share-nothing per-thread SQLite (lazily opened on first DB request, matching Rust thread_local!)
    var db = kboot_orm::Db { .. };
    defer { if db.handle != 0 { kboot_orm::db_close(db); } };

    var claims_buf: u8[>..] = [];
    var slug_buf: u8[>..] = [];
    var val_bag = kboot_validation::ValidationBag { .. };
    let _ = kboot::serve_worker_loop(app, lfd, pool, wid, 0) { is_tick, req, resp, now =>
        if !is_tick {
            handle_bench_req(rt, db, req, resp, claims_buf, slug_buf, val_bag);
        }
    };
}

thread_fn bench_http_worker(lfd: i64, pool: u64, wid: i32, port: i32) {
    run_bench_worker(lfd, pool, wid, port);
}

fn run_server(port: i32, workers: i32) {
    if workers > 1 {
        install_cancel_handlers();
        let lfd = kboot_http::listen_open_raw("127.0.0.1", port, 0);
        if lfd < 0 { exit(1); }
        defer kboot_http::listen_close_raw(lfd);
        let pool = kboot_http::pool_create_raw(workers);
        if pool == 0 { exit(1); }
        defer kboot_http::pool_free_raw(pool);

        var msg: u8[>..] = [];
        format(msg, "[INFO] KBoot-Bench listening on http://127.0.0.1:", port,
               " (framework=kboot, reactor=kqueue/epoll, threads=", workers, ", keepalive=true)");
        print(msg[..]);

        // Spawn (workers - 1) share-nothing OS worker threads and run worker 0 on main thread
        var tids: i64[>..] = [];
        for i in workers - 1 {
            tids.push(thread_spawn(bench_http_worker, lfd, pool, i + 1, port));
        }
        run_bench_worker(lfd, pool, 0, port);
        for tid in tids { thread_wait(tid); }
        exit(0);
    }

    var app = kboot::configure("KBoot-Bench", "0.9.0");
    app.host = "127.0.0.1";
    app.port = port;
    app.cors_origins = "*";
    app.workers = 1;

    let rt = kboot_http::rt_create();
    defer kboot_http::rt_free(rt);
    assert(kboot_http::rt_add(rt, "GET", "/ping", 1));
    assert(kboot_http::rt_add(rt, "GET", "/db/items/{id}", 2));
    assert(kboot_http::rt_add(rt, "GET", "/db/items", 3));
    assert(kboot_http::rt_add(rt, "POST", "/api/orders", 4));

    var db = kboot_orm::Db { .. };
    defer { if db.handle != 0 { kboot_orm::db_close(db); } };

    var claims_buf: u8[>..] = [];
    var slug_buf: u8[>..] = [];
    var val_bag = kboot_validation::ValidationBag { .. };
    let rc = kboot::serve_forever(app, 0) { is_tick, req, resp, now =>
        if !is_tick {
            handle_bench_req(rt, db, req, resp, claims_buf, slug_buf, val_bag);
        }
    };
    exit(rc);
}

fn main() {
    if arg_count() >= 2 {
        var a1: u8[>..] = []; arg(1, a1);
        if a1[..] == "--print-jwt" {
            var tok: u8[>..] = [];
            kboot_auth::jwt_sign_hs256("{\"sub\":\"usr_01\",\"role\":\"owner\",\"exp\":4000000000}", BENCH_JWT_SECRET, tok);
            print(tok[..]);
            return;
        }
        if a1[..] == "--serve" && arg_count() >= 3 {
            var a2: u8[>..] = []; arg(2, a2);
            let p, ok = parse_int(a2[..], 10);
            var workers: i32 = 1;
            if arg_count() >= 5 {
                var a3: u8[>..] = []; arg(3, a3);
                var a4: u8[>..] = []; arg(4, a4);
                if a3[..] == "--workers" {
                    let w, okw = parse_int(a4[..], 10);
                    if okw && w > 0 { workers = w as! i32; }
                }
            }
            if ok && p > 0 {
                run_server(p as! i32, workers);
                return;
            }
        }
    }

    // 1. SHA-256 4KB throughput (2000 x 4096 bytes = 8 MB)
    var payload4k: u8[>..] = [];
    for i in 4096 { payload4k.push(((i * 31 + 7) & 0xFF) as! u8); }
    var acc: u64 = 0;
    let t0 = clock_ns();
    for _ in 2000 {
        let d = kboot_auth::sha256(payload4k[..]);
        acc += d[0];
    }
    print_metric("sha256_4kb", 2000 * 4096, clock_ns() - t0, "B/s");

    // 2. SHA-256 64KB streaming throughput (256 x 65536 bytes = 16 MB)
    var payload64k: u8[>..] = [];
    for i in 65536 { payload64k.push(((i * 17 + 3) & 0xFF) as! u8); }
    let t0b = clock_ns();
    for _ in 256 {
        let d = kboot_auth::sha256(payload64k[..]);
        acc += d[0];
    }
    print_metric("sha256_64kb", 256 * 65536, clock_ns() - t0b, "B/s");

    // 3. PBKDF2-HMAC-SHA256 (5000 iterations)
    let t1 = clock_ns();
    let dk = kboot_auth::pbkdf2_sha256_block1("correct-horse-battery-staple", "kboot-salt-0123456789", 5000);
    acc += dk[0];
    print_metric("pbkdf2_5k", 5000, clock_ns() - t1, "iter/s");

    // 4. HS256 JWT Sign + Verify + exp/nbf check (10,000 roundtrips)
    let claims_in = "{\"sub\":\"usr_01\",\"email\":\"roy@kense.ai\",\"role\":\"owner\",\"exp\":4000000000}";
    var tok: u8[>..] = [];
    var claims_out: u8[>..] = [];
    let t2 = clock_ns();
    for _ in 10000 {
        tok.clear();
        claims_out.clear();
        kboot_auth::jwt_sign_hs256(claims_in, BENCH_JWT_SECRET, tok);
        let ok = kboot_auth::jwt_verify_hs256(tok[..], BENCH_JWT_SECRET, 1700000000, claims_out);
        assert(ok);
    }
    print_metric("jwt_sign_verify", 10000, clock_ns() - t2, "ops/s");

    // 5. Compile-time Validation (50,000 ops)
    let inp = BenchInput {
        email: "roy@kense.ai",
        slug: "kspace-workspace-01",
        webhook: "https://api.kense.ai/hooks/events",
        quota: 250,
    };
    var bag = kboot_validation::ValidationBag { .. };
    let t3 = clock_ns();
    for _ in 50000 {
        kboot_validation::bag_clear(bag);
        let ok = kboot_validation::validate(inp, bag);
        assert(ok);
    }
    print_metric("validate_struct", 50000, clock_ns() - t3, "ops/s");

    // 6. Single parameterized route match (100,000 ops)
    var req = kboot_http::RequestSync { .. };
    req.method = "GET";
    req.path = "/v1/workspaces/ws_alpha_01/channels/general/messages/msg_9981";
    var matched_cnt: i64 = 0;
    let t4 = clock_ns();
    for _ in 100000 {
        if kboot_http::match_route("GET", "/v1/workspaces/{ws}/channels/{ch}/messages/{id}", req) {
            matched_cnt += 1;
        }
    }
    assert(matched_cnt == 100000);
    print_metric("match_route_param", 100000, clock_ns() - t4, "ops/s");

    // 7. 20-route API table dispatch via compiled RouteTable (100,000 lookups across 4 paths)
    let rt20 = kboot_http::rt_create();
    defer kboot_http::rt_free(rt20);
    assert(kboot_http::rt_add(rt20, "GET", "/health", 0));
    assert(kboot_http::rt_add(rt20, "GET", "/ready", 1));
    assert(kboot_http::rt_add(rt20, "GET", "/metrics", 2));
    assert(kboot_http::rt_add(rt20, "GET", "/openapi.json", 3));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/auth/login", 4));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/auth/refresh", 5));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/users", 6));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/users/{id}", 7));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/users/{id}/sessions", 8));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/orgs/{org}/members", 9));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/orgs/{org}/members/{uid}", 10));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/orgs/{org}/billing", 11));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}", 12));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}/settings", 13));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}/agents", 14));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}/agents/{aid}", 15));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}/channels", 16));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}/channels/{ch}/messages", 17));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/workspaces/{ws}/channels/{ch}/messages/{id}", 18));
    assert(kboot_http::rt_add(rt20, "GET", "/v1/orders/{oid}/items/{iid}", 19));

    var pr0 = kboot_http::RequestSync { method: "GET", path: "/health", .. };
    var pr1 = kboot_http::RequestSync { method: "GET", path: "/v1/users/usr_42", .. };
    var pr2 = kboot_http::RequestSync { method: "GET", path: "/v1/orgs/kense/members/u_9", .. };
    var pr3 = kboot_http::RequestSync { method: "GET", path: "/v1/workspaces/ws_alpha_01/channels/general/messages/msg_9981", .. };
    let t4b = clock_ns();
    for i in 100000 {
        let k = i & 3;
        let rid = if k == 0 { kboot_http::rt_match(rt20, pr0) }
                  else if k == 1 { kboot_http::rt_match(rt20, pr1) }
                  else if k == 2 { kboot_http::rt_match(rt20, pr2) }
                  else { kboot_http::rt_match(rt20, pr3) };
        assert(rid >= 0);
        acc += rid as u64;
    }
    print_metric("match_route_20_table", 100000, clock_ns() - t4b, "ops/s");

    // 8. Raw HTTP/1.1 RequestSync Head Parsing (100,000 parses)
    let raw_http = "POST /api/orders?dry_run=0 HTTP/1.1\r\nHost: api.kense.ai\r\nUser-Agent: kbench/1.0\r\nAccept: application/json\r\nContent-Type: application/json\r\nAuthorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c3JfMDEifQ.sig1234567890123456789012345678901234567890123\r\nX-Trace-Id: trc_9988776655\r\nOrigin: https://app.kense.ai\r\nContent-Length: 96\r\nConnection: keep-alive\r\n\r\n";
    var pinfo: i64[16] = [0; 16];
    let t4c = clock_ns();
    for _ in 100000 {
        let pr = kboot_http::http_parse_head_fast_raw(raw_http, pinfo);
        assert(pr == 1);
        acc += pinfo[0] as u64 + pinfo[8] as u64;
    }
    print_metric("http_req_parse", 100000, clock_ns() - t4c, "ops/s");

    // 9. SQLite3 Prepared SELECT + row_to_json (20,000 queries)
    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot_orm::db_exec(db, "CREATE TABLE bench_items (id INTEGER PRIMARY KEY, slug TEXT, name TEXT, score INTEGER);")));
    let _ = kboot_orm::db_begin(db);
    for i in 100 {
        let st, _ = kboot_orm::db_prepare(db, "INSERT INTO bench_items (id, slug, name, score) VALUES (?, ?, ?, ?)");
        let _ = kboot_orm::sqlite_bind_int(st, 1, i + 1);
        var sl: u8[>..] = []; format(sl, "slug-", i + 1);
        var nm: u8[>..] = []; format(nm, "Benchmark Item ", i + 1);
        let _ = kboot_orm::sqlite_bind_text(st, 2, sl[..]);
        let _ = kboot_orm::sqlite_bind_text(st, 3, nm[..]);
        let _ = kboot_orm::sqlite_bind_int(st, 4, (i + 1) * 10);
        let _ = kboot_orm::sqlite_step(st);
        kboot_orm::sqlite_finalize(st);
    }
    let _ = kboot_orm::db_commit(db);

    var row_json: u8[>..] = [];
    let t5 = clock_ns();
    for i in 20000 {
        row_json.clear();
        assert(kboot_orm::db_query_row_json_i64(db, "SELECT id, slug, name, score FROM bench_items WHERE id = ? LIMIT 1", (i % 100) + 1, row_json));
    }
    print_metric("sqlite_select_json", 20000, clock_ns() - t5, "qps");

    // 10. Large 100-row SQLite SELECT + single-FFI batched rows_to_json (2,000 queries)
    var rows_json: u8[>..] = [];
    let t5b = clock_ns();
    for _ in 2000 {
        rows_json.clear();
        let n = kboot_orm::db_query_rows_json(db, "SELECT id, slug, name, score FROM bench_items ORDER BY id ASC LIMIT 100", rows_json);
        assert(n == 100);
        acc += rows_json.len as u64;
    }
    print_metric("json_100_rows", 2000, clock_ns() - t5b, "qps");

    // 11. Metrics inc across 64 counters (100,000 ops)
    var metrics = kboot_config::Metrics { .. };
    var mnames: u8[..63][64] = [""; 64];
    for i in 64 {
        var mn: u8[>..] = []; format(mn, "kboot_metric_counter_", i);
        mnames[i] = kboot_ddd::clip(mn[..], 63);
    }
    let t6 = clock_ns();
    for i in 100000 {
        kboot_config::metric_inc(metrics, mnames[i & 63][..], 1);
    }
    assert(kboot_config::metric_get(metrics, mnames[0][..]) > 0);
    print_metric("metrics_inc_64", 100000, clock_ns() - t6, "ops/s");

    // 12. WakeHub publish (50,000 events)
    var hub = kboot_realtime::WakeHub { .. };
    let t7 = clock_ns();
    for _ in 50000 {
        let _ = kboot_realtime::hub_publish(hub, "ws:bench:ui-wake", "wake", "{\"topics\":[\"messages\"]}");
    }
    print_metric("wakehub_publish", 50000, clock_ns() - t7, "ops/s");

    // 13. Zero-Macro Struct <-> JSON Codec (50,000 roundtrips)
    var json_buf: u8[>..] = [];
    var decoded = BenchInput { .. };
    let t8 = clock_ns();
    for _ in 50000 {
        json_buf.clear();
        kboot_validation::to_json(inp, json_buf);
        assert(kboot_validation::from_json(json_buf[..], decoded));
    }
    assert(decoded.quota == 250);
    print_metric("struct_json_rt", 50000, clock_ns() - t8, "ops/s");

    // 14. Durable SQLite Cache Put+Get (10,000 ops)
    assert(!kboot_ddd::is_err(kboot_orm::init_cache_and_lock_tables(db)));
    var cval: u8[>..] = [];
    let t9 = clock_ns();
    for i in 10000 {
        cval.clear();
        assert(!kboot_ddd::is_err(kboot_orm::cache_put(db, "bench:k", "bench-val-payload", 60000, 1000 + i)));
        assert(kboot_orm::cache_get(db, "bench:k", 1000 + i, cval));
    }
    print_metric("cache_put_get", 10000, clock_ns() - t9, "ops/s");

    // 15. Lease-Fenced Distributed Lock Acquire + Release Cycle (5,000 ops)
    var dlock = kboot_orm::DistributedLock { .. };
    let t10 = clock_ns();
    for i in 5000 {
        let got, _ = kboot_orm::lock_acquire(db, "bench:lock", 5000, 1000 + i, dlock);
        assert(got);
        let rel, _ = kboot_orm::lock_release(db, dlock);
        assert(rel);
    }
    print_metric("dist_lock_cycle", 5000, clock_ns() - t10, "ops/s");

    // 16. Durable Job Queue lifecycle: enqueue + atomic claim + lease-fenced complete (2,000 cycles)
    assert(!kboot_ddd::is_err(kboot_queue::init_queue_tables(db)));
    var jid_out: u8[>..] = [];
    var jpay: u8[>..] = [];
    var cjob = kboot_queue::ClaimedJob { .. };
    let t11 = clock_ns();
    for _ in 2000 {
        jid_out.clear();
        assert(!kboot_ddd::is_err(kboot_queue::enqueue(db, "default", "send_email", "{\"to\":\"a@b.c\"}", 0, 3, "", jid_out)));
        let now = kboot_ddd::now_ms();
        let got, _ = kboot_queue::claim_next_with_lease(db, "default", now, 30000, cjob, jpay);
        assert(got);
        assert(!kboot_ddd::is_err(kboot_queue::job_complete(db, cjob)));
    }
    print_metric("queue_enqueue_claim_ack", 2000, clock_ns() - t11, "ops/s");

    if acc == 0 { print(""); }
}
