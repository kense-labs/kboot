// Live Kense OS Infrastructure E2E:
//   1. LIVE Redis 8.x (`LayeredCache` L1+L2 SET/GET/DEL/PUBLISH + epoch invalidation)
//   2. LIVE KMQ (`kmq_http_produce` + `kmq_http_poll` + `stream_consume_atomic` idempotent/conflict)
//   3. LIVE KFS (`kfs_sigv4_headers` + `kfs_http_put_object` + `kfs_http_get_object_verified` + tamper rejection)

import std;
import os;
import kboot_ddd;
import kboot_auth;
import kboot_http;
import kboot_orm;
import kboot_realtime;
import kboot_mesh;

fn env_port(name: const u8[:]) -> i32 {
    var s: u8[>..] = [];
    assert(env(name, s) && s.len > 0);
    let v, ok = parse_int(s[..], 10);
    assert(ok && v > 0 && v <= 65535);
    return v as! i32;
}

fn main() {
    let redis_port = env_port("KBOOT_LIVE_REDIS_PORT");
    let kmq_port = env_port("KBOOT_LIVE_KMQ_PORT");
    let kfs_port = env_port("KBOOT_LIVE_KFS_PORT");
    var kmq_tok: u8[>..] = [];
    assert(env("KBOOT_LIVE_KMQ_TOKEN", kmq_tok) && kmq_tok.len > 0);
    var amz_date: u8[>..] = [];
    assert(env("KBOOT_LIVE_AMZ_DATE", amz_date) && amz_date.len >= 16);

    // -----------------------------------------------------------------------
    // 1. LIVE Redis L1+L2 LayeredCache + Epoch Revocation E2E
    // -----------------------------------------------------------------------
    var rc = kboot_realtime::redis_connect("127.0.0.1", redis_port, 3000);
    assert(rc.connected);
    defer kboot_realtime::redis_close(rc);

    var cache_a = kboot_realtime::LayeredCache { .. };
    var cache_b = kboot_realtime::LayeredCache { .. };
    assert(kboot_realtime::layered_cache_put(cache_a, rc, "kense:pol:orgA", "epoch=1;allow", 60, 1000));

    // Process A hits L1; Process B misses L1, hits LIVE Redis L2, and backfills L1!
    var out: u8[>..] = [];
    assert(kboot_realtime::layered_cache_get(cache_a, rc, "kense:pol:orgA", 30000, 1100, out) == kboot_realtime::CACHE_HIT_L1);
    assert(out[..] == "epoch=1;allow");
    assert(kboot_realtime::layered_cache_get(cache_b, rc, "kense:pol:orgA", 30000, 1100, out) == kboot_realtime::CACHE_HIT_L2);
    assert(out[..] == "epoch=1;allow" && cache_b.l2_hits == 1);
    assert(kboot_realtime::layered_cache_get(cache_b, rc, "kense:pol:orgA", 30000, 1200, out) == kboot_realtime::CACHE_HIT_L1);

    // Invalidate from Process A (deletes L1 + LIVE Redis DEL + Pub/Sub broadcast), bump epoch in Process B -> MISS!
    assert(kboot_realtime::layered_cache_invalidate(cache_a, rc, "kense:pol:orgA", "kense:cache:inv"));
    let _ = kboot_realtime::layered_cache_bump_epoch(cache_b);
    assert(kboot_realtime::layered_cache_get(cache_a, rc, "kense:pol:orgA", 30000, 1300, out) == kboot_realtime::CACHE_MISS);
    assert(kboot_realtime::layered_cache_get(cache_b, rc, "kense:pol:orgA", 30000, 1300, out) == kboot_realtime::CACHE_MISS);
    print("  [OK] LIVE Redis L1+L2 LayeredCache + Epoch Invalidation passed");

    // -----------------------------------------------------------------------
    // 2. LIVE KMQ Produce + Poll + Atomic StreamConsumerOffset E2E
    // -----------------------------------------------------------------------
    var st_p: i32 = 0; var r_p: u8[>..] = [];
    let ev_payload = "{\"event_id\":\"ev_live_1\",\"org\":\"orgA\",\"units\":42}";
    assert(kboot_mesh::kmq_http_produce("127.0.0.1", kmq_port, kmq_tok[..], "kense", "meter", 0, ev_payload, st_p, r_p));
    assert(st_p == 201 || st_p == 200 || st_p == 202);

    var st_g: i32 = 0; var r_g: u8[>..] = [];
    assert(kboot_mesh::kmq_http_poll("127.0.0.1", kmq_port, kmq_tok[..], "kense", "meter", 0, 0, 10, st_g, r_g));
    assert(st_g == 200);
    var expected_b64: u8[>..] = [];
    kboot_mesh::mesh_base64_encode(expected_b64, ev_payload);
    assert(find(r_g[..], expected_b64[..]) >= 0);

    // Consume polled KMQ message atomically with KBoot's verified StreamConsumerOffset
    var sdb, edb = kboot_orm::db_open_sqlite(":memory:");
    assert(edb.is_ok());
    defer kboot_orm::db_close(sdb);
    assert(kboot_mesh::init_stream_offset_tables(sdb).is_ok());
    var applied: i64 = 0;
    let sr1, se1 = kboot_mesh::stream_consume_atomic(sdb, "kmeter-live", "kense.meter", 0, 0, "ev_live_1", ev_payload) { tx =>
        let _ = tx; applied += 1; kboot_ddd::ok_err()
    };
    assert(se1.is_ok() && sr1 == kboot_mesh::STREAM_APPLIED && applied == 1);
    let sr2, se2 = kboot_mesh::stream_consume_atomic(sdb, "kmeter-live", "kense.meter", 0, 0, "ev_live_1", ev_payload) { tx =>
        let _ = tx; applied += 1; kboot_ddd::ok_err()
    };
    assert(se2.is_ok() && sr2 == kboot_mesh::STREAM_DUP_OK && applied == 1);
    print("  [OK] LIVE KMQ Produce + Poll + Atomic StreamConsumerOffset passed");

    // -----------------------------------------------------------------------
    // 3. LIVE KFS SigV4 Put + Verified Get + Tamper Rejection E2E
    // -----------------------------------------------------------------------
    let ak = "kfsadmin";
    let sk = "kfsadmin123";
    let region = "us-east-1";
    let art_body = "KENSE-OS-MODEL-ARTIFACT-WEIGHTS-V1-SHA256-VERIFIED";

    // PUT object to pre-created bucket `kboot-artifacts`
    var put_hdrs: u8[>..] = [];
    kboot_mesh::kfs_sigv4_headers("PUT", "127.0.0.1", kfs_port, "/kboot-artifacts/models/v1.bin",
                                  region, ak, sk, amz_date[..], art_body, put_hdrs);
    var put_sha: u8[>..] = []; var put_st: i32 = 0;
    assert(kboot_mesh::kfs_http_put_object("127.0.0.1", kfs_port, "kboot-artifacts", "models/v1.bin",
                                           art_body, put_hdrs[..], put_sha, put_st));
    assert(put_st == 200 && put_sha.len == 64);

    // GET object with exact SHA-256 verification -> succeeds!
    var get_hdrs: u8[>..] = [];
    kboot_mesh::kfs_sigv4_headers("GET", "127.0.0.1", kfs_port, "/kboot-artifacts/models/v1.bin",
                                  region, ak, sk, amz_date[..], "", get_hdrs);
    var got_body: u8[>..] = []; var get_st: i32 = 0;
    assert(kboot_mesh::kfs_http_get_object_verified("127.0.0.1", kfs_port, "kboot-artifacts", "models/v1.bin",
                                                    put_sha[..], get_hdrs[..], got_body, get_st));
    assert(get_st == 200 && got_body[..] == art_body);

    // GET object with wrong expected SHA-256 -> fails closed and wipes body!
    assert(!kboot_mesh::kfs_http_get_object_verified(
        "127.0.0.1", kfs_port, "kboot-artifacts", "models/v1.bin",
        "0000000000000000000000000000000000000000000000000000000000000000",
        get_hdrs[..], got_body, get_st));
    assert(got_body.len == 0);
    print("  [OK] LIVE KFS SigV4 Put + Verified Get + Tamper Rejection passed");

    // -----------------------------------------------------------------------
    // 4. LIVE Async-First + `using` E2E against REAL Redis 8.12 + KMQ + KFS
    // -----------------------------------------------------------------------
    assert(run_live_async_infra(redis_port, kmq_port, kfs_port, kmq_tok[..], amz_date[..]).join());
    print("  [OK] LIVE Async-First + `using` Redis + KMQ + KFS E2E passed");

    print("KBOOT_LIVE_INFRA_E2E_OK");
}

async fn run_live_async_infra(redis_port: i32, kmq_port: i32, kfs_port: i32,
                              kmq_tok: const u8[:], amz_date: const u8[:]) -> bool {
    // 4a. LIVE Async Redis (`using var rc_a`) + AsyncLayeredCache L1+L2 + Invalidate
    using var rc_a = await kboot_realtime::redis_connect_async("127.0.0.1", redis_port, 3000);
    assert(rc_a.connected);
    var ac1 = kboot_realtime::AsyncLayeredCache { .. };
    var ac2 = kboot_realtime::AsyncLayeredCache { .. };
    assert(await kboot_realtime::layered_cache_put_async(ac1, rc_a, "kense:async:pol", "allow-async", 60, 1000));
    var aout: u8[>..] = [];
    assert((await kboot_realtime::layered_cache_get_async(ac1, rc_a, "kense:async:pol", 30000, 1100, aout)) == kboot_realtime::CACHE_HIT_L1);
    assert(aout[..] == "allow-async");
    assert((await kboot_realtime::layered_cache_get_async(ac2, rc_a, "kense:async:pol", 30000, 1100, aout)) == kboot_realtime::CACHE_HIT_L2);
    assert(aout[..] == "allow-async" && ac2.l2_hits == 1);
    assert(await kboot_realtime::layered_cache_invalidate_async(ac1, rc_a, "kense:async:pol", "kense:cache:inv"));
    assert((await kboot_realtime::layered_cache_get_async(ac1, rc_a, "kense:async:pol", 30000, 1200, aout)) == kboot_realtime::CACHE_MISS);

    // 4b. LIVE Async KMQ Produce + Poll
    var ast_p: i32 = 0; var ar_p: u8[>..] = [];
    let aev = "{\"event_id\":\"ev_async_1\",\"org\":\"orgA\",\"units\":99}";
    assert(await kboot_mesh::kmq_http_produce_async("127.0.0.1", kmq_port, kmq_tok, "kense", "meter", 0, aev, ast_p, ar_p));
    assert(ast_p == 200 || ast_p == 201 || ast_p == 202);
    var ast_g: i32 = 0; var ar_g: u8[>..] = [];
    assert(await kboot_mesh::kmq_http_poll_async("127.0.0.1", kmq_port, kmq_tok, "kense", "meter", 0, 0, 10, ast_g, ar_g));
    assert(ast_g == 200);
    var ab64: u8[>..] = [];
    kboot_mesh::mesh_base64_encode(ab64, aev);
    assert(find(ar_g[..], ab64[..]) >= 0);

    // 4c. LIVE Async KFS SigV4 PUT + Verified GET
    let abody = "KENSE-OS-ASYNC-ARTIFACT-SHA256-OK";
    var ph: u8[>..] = [];
    kboot_mesh::kfs_sigv4_headers("PUT", "127.0.0.1", kfs_port, "/kboot-artifacts/models/async-v2.bin",
                                  "us-east-1", "kfsadmin", "kfsadmin123", amz_date, abody, ph);
    var psha: u8[>..] = []; var pst: i32 = 0;
    assert(await kboot_mesh::kfs_http_put_object_async("127.0.0.1", kfs_port, "kboot-artifacts", "models/async-v2.bin",
                                                       abody, ph[..], psha, pst));
    assert(pst == 200 && psha.len == 64);
    var gh: u8[>..] = [];
    kboot_mesh::kfs_sigv4_headers("GET", "127.0.0.1", kfs_port, "/kboot-artifacts/models/async-v2.bin",
                                  "us-east-1", "kfsadmin", "kfsadmin123", amz_date, "", gh);
    var gb: u8[>..] = []; var gst: i32 = 0;
    assert(await kboot_mesh::kfs_http_get_object_verified_async("127.0.0.1", kfs_port, "kboot-artifacts", "models/async-v2.bin",
                                                                psha[..], gh[..], gb, gst));
    assert(gst == 200 && gb[..] == abody);
    return true;
}
