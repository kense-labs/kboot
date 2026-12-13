// KBoot Comprehensive Performance Benchmark & Live HTTP Load-Test Harness.
// Usage:
//   ./bench_kboot              -> runs micro & DB benchmarks (prints JSON + human table)
//   ./bench_kboot --serve PORT -> starts live HTTP/1.1 benchmark server on 127.0.0.1:PORT

import std;
import os;
import net;
import kboot from "..";
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_realtime;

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

fn print_metric(name: const u8[:], ops: i64, elapsed_ns: i64, unit: const u8[:]) {
    let ms = elapsed_ns / 1000000;
    let us = elapsed_ns / 1000;
    let rate = if elapsed_ns > 0 { (ops * 1000000000) / elapsed_ns } else { 0 };
    var line: u8[>..] = [];
    format(line, "BENCH ", name, ": ops=", ops, " elapsed_ms=", ms, " elapsed_us=", us, " rate=", rate, " ", unit, "\n");
    print(line[..]);
}

fn handle_bench_req(db: const kboot_orm::Db&, req: kboot_http::Request&, resp: kboot_http::Response&) {
    if kboot_http::match_route("GET", "/ping", req) {
        kboot_http::resp_json(resp, 200, "{\"ok\":true}");
        return;
    }
    if kboot_http::match_route("GET", "/db/items/{id}", req) {
        let id_s = kboot_http::req_param(req, "id");
        let id_v, ok = parse_int(id_s, 10);
        if !ok {
            kboot_http::resp_json(resp, 400, "{\"error\":\"bad_id\"}");
            return;
        }
        let st, err = kboot_orm::db_prepare(db, "SELECT id, slug, name FROM items WHERE id = ? LIMIT 1");
        if kboot_ddd::is_err(err) {
            kboot_http::resp_json(resp, 500, "{\"error\":\"db\"}");
            return;
        }
        defer kboot_orm::sqlite_finalize(st);
        let _ = kboot_orm::sqlite_bind_int(st, 1, id_v);
        if kboot_orm::sqlite_step(st) == kboot_orm::SQLITE_ROW {
            var out: u8[>..] = [];
            kboot_orm::row_to_json(st, out);
            kboot_http::resp_json(resp, 200, out[..]);
        } else {
            kboot_http::resp_json(resp, 404, "{\"error\":\"not_found\"}");
        }
        return;
    }
}

fn run_server(port: i32, workers: i32) {
    var app = kboot::configure("KBoot-Bench", "1.0.0");
    app.host = "127.0.0.1";
    app.port = port;
    app.cors_origins = "*";
    app.workers = workers;

    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    let _ = kboot_orm::db_exec(db, "CREATE TABLE items (id INTEGER PRIMARY KEY, slug TEXT, name TEXT);");
    for i in 20 {
        let ins, _ = kboot_orm::db_prepare(db, "INSERT INTO items (id, slug, name) VALUES (?, ?, ?)");
        let _ = kboot_orm::sqlite_bind_int(ins, 1, i + 1);
        var sl: u8[>..] = []; format(sl, "item-", i + 1);
        var nm: u8[>..] = []; format(nm, "Item ", i + 1);
        let _ = kboot_orm::sqlite_bind_text(ins, 2, sl[..]);
        let _ = kboot_orm::sqlite_bind_text(ins, 3, nm[..]);
        let _ = kboot_orm::sqlite_step(ins);
        kboot_orm::sqlite_finalize(ins);
    }

    let rc = kboot::serve_forever(app, 0) { is_tick, req, resp, now =>
        if !is_tick {
            handle_bench_req(db, req, resp);
        }
    };
    exit(rc);
}

fn main() {
    if arg_count() >= 3 {
        var a1: u8[>..] = []; arg(1, a1);
        var a2: u8[>..] = []; arg(2, a2);
        if a1[..] == "--serve" {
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

    // 1. SHA-256 throughput (2000 x 4096 bytes = 8 MB)
    var payload4k: u8[>..] = [];
    for i in 4096 { payload4k.push(((i * 31 + 7) & 0xFF) as! u8); }
    var sha_acc: u64 = 0;
    let t0 = clock_ns();
    for _ in 2000 {
        let d = kboot_auth::sha256(payload4k[..]);
        sha_acc += d[0];
    }
    let dt_sha = clock_ns() - t0;
    print_metric("sha256_4kb", 2000 * 4096, dt_sha, "B/s");

    // 2. PBKDF2-HMAC-SHA256 (5000 iterations)
    let t1 = clock_ns();
    let dk = kboot_auth::pbkdf2_sha256_block1("correct-horse-battery-staple", "kboot-salt-0123456789", 5000);
    let dt_pbkdf2 = clock_ns() - t1;
    sha_acc += dk[0];
    print_metric("pbkdf2_5k", 5000, dt_pbkdf2, "iter/s");

    // 3. HS256 JWT Sign + Verify (10,000 roundtrips)
    let secret = "kboot-benchmark-jwt-secret-key-2026";
    let claims_in = "{\"sub\":\"usr_01\",\"email\":\"roy@kense.ai\",\"role\":\"owner\",\"exp\":4000000000}";
    var tok: u8[>..] = [];
    var claims_out: u8[>..] = [];
    let t2 = clock_ns();
    for _ in 10000 {
        tok.clear();
        claims_out.clear();
        kboot_auth::jwt_sign_hs256(claims_in, secret, tok);
        let ok = kboot_auth::jwt_verify_hs256(tok[..], secret, 1700000000, claims_out);
        assert(ok);
    }
    let dt_jwt = clock_ns() - t2;
    print_metric("jwt_sign_verify", 10000, dt_jwt, "ops/s");

    // 4. Compile-time Validation (50,000 ops)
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
    let dt_val = clock_ns() - t3;
    print_metric("validate_struct", 50000, dt_val, "ops/s");

    // 5. Route matching (static + parameterized, 100,000 ops)
    var req = kboot_http::Request { .. };
    req.method = "GET";
    req.path = "/v1/workspaces/ws_alpha_01/channels/general/messages/msg_9981";
    var matched_cnt: i64 = 0;
    let t4 = clock_ns();
    for _ in 100000 {
        if kboot_http::match_route("GET", "/v1/workspaces/{ws}/channels/{ch}/messages/{id}", req) {
            matched_cnt += 1;
        }
    }
    let dt_route = clock_ns() - t4;
    assert(matched_cnt == 100000);
    print_metric("match_route_param", 100000, dt_route, "ops/s");

    // 6. SQLite3 Prepared SELECT + row_to_json (20,000 queries)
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
        let st, err = kboot_orm::db_prepare(db, "SELECT id, slug, name, score FROM bench_items WHERE id = ? LIMIT 1");
        assert(!kboot_ddd::is_err(err));
        let _ = kboot_orm::sqlite_bind_int(st, 1, (i % 100) + 1);
        let rc = kboot_orm::sqlite_step(st);
        assert(rc == kboot_orm::SQLITE_ROW);
        kboot_orm::row_to_json(st, row_json);
        kboot_orm::sqlite_finalize(st);
    }
    let dt_sql = clock_ns() - t5;
    print_metric("sqlite_select_json", 20000, dt_sql, "qps");

    // 7. Metrics inc across 64 counters (100,000 ops)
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
    let dt_met = clock_ns() - t6;
    assert(kboot_config::metric_get(metrics, mnames[0][..]) > 0);
    print_metric("metrics_inc_64", 100000, dt_met, "ops/s");

    // 8. WakeHub publish (50,000 events)
    var hub = kboot_realtime::WakeHub { .. };
    let t7 = clock_ns();
    for _ in 50000 {
        let _ = kboot_realtime::hub_publish(hub, "ws:bench:ui-wake", "wake", "{\"topics\":[\"messages\"]}");
    }
    let dt_hub = clock_ns() - t7;
    print_metric("wakehub_publish", 50000, dt_hub, "ops/s");

    // 9. Zero-Macro Struct <-> JSON Codec (50,000 roundtrips)
    var json_buf: u8[>..] = [];
    var decoded = BenchInput { .. };
    let t8 = clock_ns();
    for _ in 50000 {
        json_buf.clear();
        kboot_validation::to_json(inp, json_buf);
        let ok = kboot_validation::from_json(json_buf[..], decoded);
        assert(ok);
    }
    let dt_codec = clock_ns() - t8;
    print_metric("struct_json_rt", 50000, dt_codec, "ops/s");

    // 10. Durable Cache Put+Get & Lease-Fenced Distributed Lock (10,000 ops)
    assert(!kboot_ddd::is_err(kboot_orm::init_cache_and_lock_tables(db)));
    var cval: u8[>..] = [];
    let t9 = clock_ns();
    for i in 10000 {
        cval.clear();
        let _ = kboot_orm::cache_put(db, "bench:k", "bench-val-payload", 60000, 1000 + i);
        let hit = kboot_orm::cache_get(db, "bench:k", 1000 + i, cval);
        assert(hit);
    }
    let dt_cache = clock_ns() - t9;
    print_metric("cache_put_get", 10000, dt_cache, "ops/s");

    var dlock = kboot_orm::DistributedLock { .. };
    let t10 = clock_ns();
    for i in 5000 {
        let ok_a, _ = kboot_orm::lock_acquire(db, "bench:lock", 5000, 1000 + i, dlock);
        assert(ok_a);
        let ok_r, _ = kboot_orm::lock_release(db, dlock);
        assert(ok_r);
    }
    let dt_lock = clock_ns() - t10;
    print_metric("dist_lock_cycle", 5000, dt_lock, "ops/s");

    assert(sha_acc != 999999999999);
}
