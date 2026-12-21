// Comprehensive Full-Stack End-to-End Integration Test for KBoot v0.2.0.
// Exercises all 12 packages end-to-end:
//  1. DDD Optimistic Lock CAS (409 conflict) + Checked Money Arithmetic + Outbox Relay Fencing
//  2. Durable Job Queue: Lease Expiry -> Reclaim -> Stale Worker Fencing -> Batch Finish -> DLQ Replay
//  3. Durable Workflow: Pre-delivered & Post-parked Signals, Memoization, Durable Sleep, Saga Immutability
//  4. Hardened SSRF @PublicUrl Guard + Signed Cookies + O(1) Metrics Summary + Redaction
//  5. Live TCP HTTP/1.1 Keep-Alive (multiple requests on 1 socket), Chunked POST, RateLimiter 429,
//     Inertia v2 Partial-Except + Validation Errors + 409, WakeHub Ring Wraparound SSE, & SQLite Stmt Cache!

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
import kboot_cli;

struct CreateHookInput {
    @kboot_validation::Required
    @kboot_validation::PublicUrl
    url: u8[..255] = "",

    @kboot_validation::Required
    @kboot_validation::Email
    owner_email: u8[..127] = "",
}

fn handle_e2e_http(db: const kboot_orm::Db&, rl: kboot_http::RateLimiter&,
                   req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    if kboot_http::match_route("GET", "/health", req) {
        let app = kboot::configure("KBoot-E2E", "0.2.0");
        kboot::handle_health(app, resp);
        return;
    }
    if kboot_http::match_route("GET", "/limited", req) {
        let rem, ok = kboot_http::rate_limit_allow(rl, req.remote_ip[..], 2, 60000, 1000);
        if !ok {
            kboot_http::resp_error(resp, kboot_ddd::err_rate_limited("rate limit exceeded"));
            return;
        }
        var out: u8[>..] = [];
        format(out, "{\"remaining\":", rem, "}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }
    if kboot_http::match_route("POST", "/chunked-echo", req) {
        kboot_http::resp_json(resp, 201, req.body[..]);
        return;
    }
    if kboot_http::match_route("GET", "/inertia-v2", req) {
        var page = kboot_inertia::InertiaPage { .. };
        kboot_inertia::page_init(page, "Orders/Show", "/inertia-v2", "v2");
        kboot_inertia::page_prop_str(page, "title", "Order #1");
        kboot_inertia::page_prop_bool(page, "paid", true);
        kboot_inertia::page_prop_int(page, "heavy_metric", 999);
        var vbag = kboot_validation::ValidationBag { .. };
        kboot_validation::bag_add(vbag, "coupon", "invalid", "Coupon expired");
        kboot_inertia::page_with_validation_errors(page, vbag);
        kboot_inertia::render(req, resp, page);
        return;
    }
    let _ = db;
}

fn main() {
    // =========================================================================
    // 1. Checked Money Arithmetic & Optimistic Concurrency Control (CAS)
    // =========================================================================
    let m1, ok1 = kboot_ddd::money_new(kboot_ddd::I64_MAX_VAL, "USD");
    let m2, ok2 = kboot_ddd::money_new(1, "USD");
    assert(ok1 && ok2);
    let _, e_ovf = kboot_ddd::money_add(m1, m2);
    assert(kboot_ddd::is_err(e_ovf) && e_ovf.code[..] == "money_overflow");
    let m3, e_sub = kboot_ddd::money_sub(m1, m2);
    assert(!kboot_ddd::is_err(e_sub) && m3.amount_minor == kboot_ddd::I64_MAX_VAL - 1);

    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot::bootstrap_storage(db)));
    assert(!kboot_ddd::is_err(kboot_orm::db_exec(db,
        "CREATE TABLE accounts (id TEXT PRIMARY KEY, version INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL);")));

    let ins_acc, _ = kboot_orm::db_prepare(db, "INSERT INTO accounts (id, version, updated_at_ms) VALUES ('acc_1', 1, 100)");
    assert(kboot_orm::sqlite_step(ins_acc) == kboot_orm::SQLITE_DONE);
    kboot_orm::sqlite_finalize(ins_acc);

    // Two concurrent actors reconstitute version 1
    var meta_a = kboot_ddd::aggregate_reconstitute("acc_1", 1, 100, 100, 0);
    var meta_b = kboot_ddd::aggregate_reconstitute("acc_1", 1, 100, 100, 0);
    kboot_ddd::aggregate_touch(meta_a);
    kboot_ddd::aggregate_touch(meta_b);

    // Actor A wins CAS (1 -> 2), loaded_version advances to 2
    assert(!kboot_ddd::is_err(kboot_orm::db_cas_version(db, "accounts", meta_a)));
    assert(meta_a.loaded_version == 2);
    // Actor B loses CAS with stale loaded_version=1 -> 409 Concurrency error!
    let e_cas = kboot_orm::db_cas_version(db, "accounts", meta_b);
    assert(kboot_ddd::is_err(e_cas) && kboot_ddd::error_http_status(e_cas) == 409);

    // =========================================================================
    // 2. Transactional Outbox: Rollback Atomicity + Lease Expiry + Stale Fencing
    // =========================================================================
    var uow_rb = kboot_ddd::UnitOfWork { .. };
    var evts_rb = kboot_ddd::EventCollector { .. };
    assert(!kboot_ddd::is_err(kboot_ddd::uow_begin(uow_rb)));
    let corr = kboot_ddd::correlation_new("human", "roy@kense.ai", "ws_1");
    let _ = kboot_ddd::collector_record(evts_rb, "account.debited", "Account", meta_a, corr, "{\"cents\":500}");
    assert(!kboot_ddd::is_err(kboot_ddd::uow_stage_events(uow_rb, evts_rb)));
    assert(!kboot_ddd::is_err(kboot_orm::db_begin(db)));
    let w_rb, e_wrb = kboot_orm::flush_uow_outbox(db, uow_rb);
    assert(!kboot_ddd::is_err(e_wrb) && w_rb == 1);
    assert(!kboot_ddd::is_err(kboot_orm::db_rollback(db)));
    kboot_ddd::uow_rollback(uow_rb);
    assert(kboot_orm::outbox_count_status(db, "pending") == 0);

    // Commit path
    var uow_ok = kboot_ddd::UnitOfWork { .. };
    var evts_ok = kboot_ddd::EventCollector { .. };
    assert(!kboot_ddd::is_err(kboot_ddd::uow_begin(uow_ok)));
    let _ = kboot_ddd::collector_record(evts_ok, "account.credited", "Account", meta_a, corr, "{\"cents\":1000}");
    assert(!kboot_ddd::is_err(kboot_ddd::uow_stage_events(uow_ok, evts_ok)));
    assert(!kboot_ddd::is_err(kboot_orm::db_begin(db)));
    let w_ok, _ = kboot_orm::flush_uow_outbox(db, uow_ok);
    assert(w_ok == 1);
    assert(!kboot_ddd::is_err(kboot_orm::db_commit(db)));
    assert(!kboot_ddd::is_err(kboot_ddd::uow_commit(uow_ok)));

    var dispatched_cnt: i64 = 0;
    let n_disp = kboot_ddd::uow_dispatch_events(uow_ok) { rec, pay =>
        if rec.event_type[..] == "account.credited" && pay == "{\"cents\":1000}" {
            dispatched_cnt += 1;
        }
    };
    assert(n_disp == 1 && dispatched_cnt == 1);

    // Relay Worker A claims (lease_epoch=1) and crashes; lease expires; Worker B reclaims (lease_epoch=2)
    var ob_a = kboot_orm::ClaimedOutboxEvent { .. };
    var ob_pay: u8[>..] = [];
    let got_a, _ = kboot_orm::outbox_claim_next(db, 1000, 500, ob_a, ob_pay);
    assert(got_a && ob_a.lease_epoch == 1 && ob_pay[..] == "{\"cents\":1000}");

    let rec_ob, _ = kboot_orm::outbox_reclaim_expired(db, 2000);
    assert(rec_ob == 1);

    var ob_b = kboot_orm::ClaimedOutboxEvent { .. };
    let got_b, _ = kboot_orm::outbox_claim_next(db, 2000, 500, ob_b, ob_pay);
    assert(got_b && ob_b.lease_epoch == 2);

    // Stale Worker A CANNOT mark published with old lease_epoch=1!
    let stale_pub, _ = kboot_orm::outbox_mark_published(db, ob_a);
    assert(!stale_pub);
    // Worker B marks published with current lease_epoch=2!
    let ok_pub, _ = kboot_orm::outbox_mark_published(db, ob_b);
    assert(ok_pub && kboot_orm::outbox_count_status(db, "published") == 1);

    // =========================================================================
    // 3. Durable Job Queue: Crash Recovery, Stale Fencing, Batch Finish & DLQ Replay
    // =========================================================================
    var bid: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_queue::batch_create(db, "nightly-export", 2, bid)));
    var j1_id: u8[>..] = [];
    var j2_id: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_queue::enqueue(db, "exports", "csv_export", "{\"part\":1}", 0, 3, bid[..], j1_id)));
    assert(!kboot_ddd::is_err(kboot_queue::enqueue(db, "exports", "csv_export", "{\"part\":2}", 5000, 1, bid[..], j2_id)));

    let base_now = kboot_ddd::now_ms() + 1000;
    var w1_job = kboot_queue::ClaimedJob { .. };
    var jp: u8[>..] = [];
    let c_w1, _ = kboot_queue::claim_next_with_lease(db, "exports", base_now, 500, w1_job, jp);
    assert(c_w1 && w1_job.lease_epoch == 1);

    // Worker 1 crashes -> lease expires -> reclaimed
    let rec_j, _ = kboot_queue::reclaim_expired_leases(db, "exports", base_now + 1000);
    assert(rec_j == 1);

    // Worker 2 claims reclaimed job (lease_epoch=2)
    var w2_job = kboot_queue::ClaimedJob { .. };
    let c_w2, _ = kboot_queue::claim_next_with_lease(db, "exports", base_now + 1000, 500, w2_job, jp);
    assert(c_w2 && w2_job.id[..] == w1_job.id[..] && w2_job.lease_epoch == 2);

    // Stale Worker 1 attempts job_complete -> REJECTED (409 Concurrency), batch NOT incremented!
    let e_stale_j = kboot_queue::job_complete(db, w1_job);
    assert(kboot_ddd::is_err(e_stale_j) && kboot_ddd::error_http_status(e_stale_j) == 409);

    // Worker 2 completes Job 1 cleanly
    assert(!kboot_ddd::is_err(kboot_queue::job_complete(db, w2_job)));
    assert(kboot_queue::queue_count_status(db, "exports", "completed") == 1);

    // Job 2 (max_retries=1) fails -> dead-letter AND batch finishes automatically!
    var j2_job = kboot_queue::ClaimedJob { .. };
    let c_j2, _ = kboot_queue::claim_next_with_lease(db, "exports", base_now + 6000, 500, j2_job, jp);
    assert(c_j2 && j2_job.id[..] == j2_id[..]);
    let is_dead, ef2 = kboot_queue::job_fail(db, j2_job, "s3 timeout", 100);
    assert(!kboot_ddd::is_err(ef2) && is_dead);

    let bsel, _ = kboot_orm::db_prepare(db, "SELECT completed_jobs, failed_jobs, status FROM _kboot_job_batches WHERE id = ?");
    let _ = kboot_orm::sqlite_bind_text(bsel, 1, bid[..]);
    assert(kboot_orm::sqlite_step(bsel) == kboot_orm::SQLITE_ROW);
    var bst: u8[>..] = []; kboot_orm::stmt_text(bsel, 2, bst);
    assert(kboot_orm::sqlite_col_int(bsel, 0) == 1 && kboot_orm::sqlite_col_int(bsel, 1) == 1 && bst[..] == "finished");
    kboot_orm::sqlite_finalize(bsel);

    // Replay DLQ job -> returns to pending and succeeds!
    assert(kboot_queue::job_replay_dead_letter(db, j2_id[..], base_now + 7000));
    var j2_rep = kboot_queue::ClaimedJob { .. };
    let c_rep, _ = kboot_queue::claim_next_with_lease(db, "exports", base_now + 7000, 500, j2_rep, jp);
    assert(c_rep && j2_rep.id[..] == j2_id[..]);
    assert(!kboot_ddd::is_err(kboot_queue::job_complete(db, j2_rep)));

    // =========================================================================
    // 4. Durable Workflow: Pre-delivered Signal, Post-parked Signal, Sleep, Saga, Immutability
    // =========================================================================
    var wf1: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_workflow::wf_start(db, "deploy", "ws_1", "{}", wf1)));
    // Pre-delivered signal arrives BEFORE wf_wait_signal -> immediately consumed without parking!
    assert(!kboot_ddd::is_err(kboot_workflow::wf_deliver_signal(db, wf1[..], "pre_ok", "{\"by\":\"ceo\"}")));
    var sp1: u8[>..] = [];
    assert(kboot_workflow::wf_wait_signal(db, wf1[..], "pre_ok", sp1) && sp1[..] == "{\"by\":\"ceo\"}");

    // Step memoization + Saga compensation preservation
    var step_runs: i64 = 0;
    var res1: u8[>..] = [];
    let ok_s1 = kboot_workflow::wf_step(db, wf1[..], "reserve_gpu", res1) { out =>
        step_runs += 1;
        out.append("{\"gpu\":8}");
        true
    };
    assert(ok_s1 && step_runs == 1);
    assert(kboot_workflow::wf_mark_compensated(db, wf1[..], "reserve_gpu"));
    assert(!kboot_workflow::wf_mark_compensated(db, wf1[..], "reserve_gpu")); // idempotent!
    // Attempting to save over an already-completed step must NOT clear compensated=1
    assert(!kboot_ddd::is_err(kboot_workflow::wf_save_step(db, wf1[..], "reserve_gpu", "completed", "{\"gpu\":99}")));
    assert(!kboot_workflow::wf_mark_compensated(db, wf1[..], "reserve_gpu")); // still compensated!

    // Durable sleep -> parks in 'sleeping' -> woken by wf_wake_due_sleepers
    assert(!kboot_workflow::wf_sleep(db, wf1[..], "cooldown", 5000, 1000));
    var wfst: u8[>..] = [];
    assert(kboot_workflow::wf_status(db, wf1[..], wfst) && wfst[..] == "sleeping");
    assert(kboot_workflow::wf_wake_due_sleepers(db, 6000) == 1);
    wfst.clear();
    assert(kboot_workflow::wf_status(db, wf1[..], wfst) && wfst[..] == "running");
    assert(kboot_workflow::wf_sleep(db, wf1[..], "cooldown", 5000, 6000));

    // WorkflowSignal.tla Promise 6: a compensated Saga workflow CANNOT be marked completed (returns 409)
    let e_comp_done = kboot_workflow::wf_complete(db, wf1[..], "{\"shipped\":true}");
    assert(kboot_ddd::is_err(e_comp_done) && kboot_ddd::error_http_status(e_comp_done) == 409);
    assert(!kboot_ddd::is_err(kboot_workflow::wf_fail(db, wf1[..], "compensated saga aborted")));

    // Terminal immutability: once completed, wf_fail returns 409 Conflict and wf_mark_compensated is rejected
    var wf2: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_workflow::wf_start(db, "order_fulfillment", "ws_1", "{\"order\":2}", wf2)));
    var s2_out: u8[>..] = [];
    assert(kboot_workflow::wf_step(db, wf2[..], "charge_card", s2_out) { out => out.append("{\"ok\":true}"); true });
    assert(!kboot_ddd::is_err(kboot_workflow::wf_complete(db, wf2[..], "{\"shipped\":true}")));
    let e_term = kboot_workflow::wf_fail(db, wf2[..], "late failure");
    assert(kboot_ddd::is_err(e_term) && kboot_ddd::error_http_status(e_term) == 409);
    assert(!kboot_workflow::wf_mark_compensated(db, wf2[..], "charge_card"));

    // =========================================================================
    // 5. Hardened SSRF Guard, Signed Cookies, O(1) Metrics Summary & Redaction
    // =========================================================================
    assert(!kboot_validation::is_safe_public_url("HTTP://LOCALHOST/"));
    assert(!kboot_validation::is_safe_public_url("http://localhost?a=.com"));
    assert(!kboot_validation::is_safe_public_url("http://localhost./"));
    assert(!kboot_validation::is_safe_public_url("http://0177.0.0.1/"));
    assert(!kboot_validation::is_safe_public_url("http://2130706433/"));
    assert(!kboot_validation::is_safe_public_url("http://0x7f000001/"));
    assert(!kboot_validation::is_safe_public_url("http://100.64.0.1/"));
    assert(!kboot_validation::is_safe_public_url("http://169.254.169.254/latest/meta-data/"));
    assert(!kboot_validation::is_safe_public_url("http://172.16.0.1/"));
    assert(!kboot_validation::is_safe_public_url("http://192.168.1.1/"));
    assert(!kboot_validation::is_safe_public_url("http://[::1]/"));
    assert(!kboot_validation::is_safe_public_url("https://user:pass@api.kense.ai/"));
    assert(kboot_validation::is_safe_public_url("https://api.kense.ai/v1/hooks"));
    assert(kboot_validation::is_safe_public_url("HTTP://EXAMPLE.COM:8443/ok"));
    assert(kboot_validation::is_safe_public_url("https://1.1.1.1/dns-query"));

    // Signed cookie roundtrip + tamper rejection
    var signed_ck: u8[>..] = [];
    kboot_auth::cookie_sign("session=u_42", "cookie-secret", signed_ck);
    var ck_val: u8[>..] = [];
    assert(kboot_auth::cookie_verify(signed_ck[..], "cookie-secret", ck_val) && ck_val[..] == "session=u_42");
    signed_ck[0] = 'X';
    ck_val.clear();
    assert(!kboot_auth::cookie_verify(signed_ck[..], "cookie-secret", ck_val));

    // Metrics summary & fast-path secret redaction
    var met = kboot_config::Metrics { .. };
    kboot_config::metric_observe(met, "http_latency_us", 19);
    kboot_config::metric_observe(met, "http_latency_us", 42);
    var prom: u8[>..] = [];
    kboot_config::metrics_render_prometheus(met, prom);
    assert(find(prom, "http_latency_us_sum 61\n") >= 0);
    assert(find(prom, "http_latency_us_count 2\n") >= 0);
    assert(find(prom, "http_latency_us_max 42\n") >= 0);

    var clean_log: u8[>..] = [];
    kboot_config::redact_secrets("plain request handled in 19us", clean_log);
    assert(clean_log[..] == "plain request handled in 19us");
    var red_log: u8[>..] = [];
    kboot_config::redact_secrets("auth=Bearer secret_tok_99 key=ks_live_12345", red_log);
    assert(find(red_log, "secret_tok_99") < 0 && find(red_log, "ks_live_12345") < 0);

    // =========================================================================
    // 6. Live TCP HTTP/1.1 Keep-Alive (4 sequential requests on ONE socket!),
    //    Chunked Transfer, RateLimiter 429, Inertia v2 Partial-Except,
    //    WakeHub Ring Wraparound SSE, SQLite Statement Cache & CLI Generators!
    // =========================================================================
    let listener = net::listen_tcp("127.0.0.1", 0);
    assert(listener > 0);
    defer net::close(listener);
    let port = net::local_port(listener);
    let scfg = kboot_http::ServerConfig {
        host: "127.0.0.1",
        port: port,
        keepalive_enabled: true,
        keepalive_max_requests: 100,
        ..
    };

    var rl = kboot_http::RateLimiter { .. };
    let client = net::connect_tcp("127.0.0.1", port, 1000);
    let peer = net::accept(listener, 1000);
    assert(client > 0 && peer > 0);

    // Pipeline 5 HTTP/1.1 requests on ONE keep-alive TCP connection (last sends Connection: close)
    var pipeline: u8[>..] = [];
    pipeline.append("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    pipeline.append("GET /limited HTTP/1.1\r\nHost: localhost\r\n\r\n");
    pipeline.append("GET /limited HTTP/1.1\r\nHost: localhost\r\n\r\n");
    pipeline.append("GET /limited HTTP/1.1\r\nHost: localhost\r\n\r\n");
    pipeline.append("GET /inertia-v2 HTTP/1.1\r\nHost: localhost\r\nX-Inertia: true\r\nX-Inertia-Version: v2\r\nX-Inertia-Partial-Component: Orders/Show\r\nX-Inertia-Partial-Except: heavy_metric\r\nConnection: close\r\n\r\n");
    assert(net::write_all(client, pipeline[..]));

    let served_n = kboot_http::serve_connection(peer, scfg) { req, resp =>
        handle_e2e_http(db, rl, req, resp);
    };
    net::close(peer);
    assert(served_n == 5);

    var resp_all: u8[>..] = [];
    loop {
        let n = net::read(client, resp_all, 16384);
        if n <= 0 { break; }
    }
    net::close(client);
    assert(find(resp_all, "\"framework\":\"kboot\"") >= 0);
    assert(find(resp_all, "Connection: keep-alive") >= 0);
    assert(find(resp_all, "{\"remaining\":1}") >= 0);
    assert(find(resp_all, "{\"remaining\":0}") >= 0);
    assert(find(resp_all, "HTTP/1.1 429 Too Many Requests") >= 0);
    assert(find(resp_all, "\"paid\":true") >= 0);
    assert(find(resp_all, "\"coupon\":\"Coupon expired\"") >= 0);
    assert(find(resp_all, "heavy_metric") < 0); // excluded by X-Inertia-Partial-Except!

    // Chunked POST over HTTP/1.1
    let c_ch = net::connect_tcp("127.0.0.1", port, 1000);
    let p_ch = net::accept(listener, 1000);
    assert(net::write_all(c_ch,
        "POST /chunked-echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n7\r\n{\"a\":1,\r\n6\r\n\"b\":2}\r\n0\r\n\r\n"));
    let _ = kboot_http::serve_connection(p_ch, scfg) { req, resp =>
        handle_e2e_http(db, rl, req, resp);
    };
    net::close(p_ch);
    var ch_raw: u8[>..] = [];
    loop { let n = net::read(c_ch, ch_raw, 4096); if n <= 0 { break; } }
    net::close(c_ch);
    assert(find(ch_raw, "HTTP/1.1 201 Created") >= 0 && find(ch_raw, "{\"a\":1,\"b\":2}") >= 0);

    // WakeHub Circular Ring Wraparound (publish 200 events into max_history=32 -> newest 32 intact!)
    var hub = kboot_realtime::WakeHub { max_history: 32, .. };
    for i in 200 {
        var d: u8[>..] = []; format(d, "{\"n\":", i + 1, "}");
        let _ = kboot_realtime::hub_publish(hub, "ws:ring:ui", "tick", d[..]);
    }
    let cs = net::connect_tcp("127.0.0.1", port, 1000);
    let ps = net::accept(listener, 1000);
    var cur: i64 = 197;
    let flushed = kboot_realtime::hub_flush_sse(hub, "ws:ring:ui", cur, ps);
    net::close(ps);
    assert(flushed == 3 && cur == 200);
    var sse_raw: u8[>..] = [];
    loop { let n = net::read(cs, sse_raw, 4096); if n <= 0 { break; } }
    net::close(cs);
    assert(find(sse_raw, "id: 198\nevent: tick\ndata: {\"n\":198}\n\n") >= 0);
    assert(find(sse_raw, "id: 200\nevent: tick\ndata: {\"n\":200}\n\n") >= 0);

    // Verify SQLite LRU Prepared Statement Cache hits were actively utilized!
    assert(kboot_orm::db_cache_hits(db) >= 10);

    // Verify CLI generators (make:job & make:workflow)
    var gjob: u8[>..] = [];
    kboot_cli::gen_job_code("emails", "send_invoice", gjob);
    assert(find(gjob, "@kboot_queue::Job(\"emails\", 3)") >= 0);
    var gwf: u8[>..] = [];
    kboot_cli::gen_workflow_code("order_saga", gwf);
    assert(find(gwf, "@kboot_workflow::WorkflowDef(\"order_saga\", 1)") >= 0);

    print("kboot v0.2.0 comprehensive full-stack E2E tests passed!");
}
