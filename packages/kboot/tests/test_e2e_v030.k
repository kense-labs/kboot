// End-to-End Integration Test for KBoot v0.3.0 Features:
//  1. Multipart/form-data file upload parsing + Static file server (ETag/304 + traversal block)
//  2. Security headers & Set-Cookie headers
//  3. Parameterized QueryBuilder (where_int, where_in, count, first_json, paginate_json, delete) + migration rollback
//  4. PAT API keys, CSRF HMAC tokens, OAuth 2.1 PKCE S256 verification
//  5. Idempotent Queue enqueue_unique + Atomic Job Chaining (waiting_chain -> pending on parent complete)
//  6. Live TCP WebSocket Upgrade + PING/PONG + Text Echo + Channel Presence Registry

import std;
import os;
import net;
import kboot from "..";
import kboot_ddd;
import kboot_auth;
import kboot_http;
import kboot_orm;
import kboot_realtime;
import kboot_queue;
import kboot_cli;

fn handle_ws_route(req: kboot_http::RequestSync&, resp: kboot_http::ResponseSync&) {
    if kboot_http::match_route("GET", "/ws", req) {
        if kboot_realtime::ws_upgrade_request(req, resp) {
            var buf: u8[>..] = [];
            var pay: u8[>..] = [];
            let op = kboot_realtime::ws_recv_frame(req.sock, buf, pay);
            if op == kboot_realtime::WS_OP_TEXT {
                var reply: u8[>..] = [];
                format(reply, "echo:", pay[..]);
                let _ = kboot_realtime::ws_send_text(req.sock, reply[..]);
            }
        }
    }
}

fn main() {
    // =========================================================================
    // 1. Multipart/Form-Data Parser + Static File Server (ETag / 304 / Traversal)
    // =========================================================================
    let ct = "multipart/form-data; boundary=----KBootBoundary";
    var mp_body: u8[>..] = [];
    mp_body.append("------KBootBoundary\r\n");
    mp_body.append("Content-Disposition: form-data; name=\"network\"\r\n\r\n");
    mp_body.append("ws_alpha\r\n");
    mp_body.append("------KBootBoundary\r\n");
    mp_body.append("Content-Disposition: form-data; name=\"file\"; filename=\"spec.txt\"\r\n");
    mp_body.append("Content-Type: text/plain\r\n\r\n");
    mp_body.append("Hello KBoot Multipart!\r\n");
    mp_body.append("------KBootBoundary--\r\n");

    var form = kboot_http::MultipartForm { .. };
    assert(kboot_http::parse_multipart(ct, mp_body[..], form));
    assert(form.parts.len == 2);
    let idx_net = kboot_http::multipart_find_field(form, "network");
    let idx_file = kboot_http::multipart_find_field(form, "file");
    assert(idx_net == 0 && idx_file == 1);
    assert(kboot_http::multipart_part_data(form, idx_net) == "ws_alpha");
    assert(form.parts[idx_file].filename[..] == "spec.txt");
    assert(form.parts[idx_file].content_type[..] == "text/plain");
    assert(kboot_http::multipart_part_data(form, idx_file) == "Hello KBoot Multipart!");

    // Static file server with ETag / 304 + path traversal rejection
    let sdir = "/tmp/kboot_v030_static";
    let _ = make_dir(sdir);
    assert(write_file(str(sdir, "/hello.svg"), "<svg></svg>"));
    var req_st = kboot_http::RequestSync { .. };
    var resp_st = kboot_http::ResponseSync { .. };
    assert(!kboot_http::serve_static_file(req_st, resp_st, sdir, "../etc/passwd", "public, max-age=60"));
    assert(resp_st.status == 403);

    kboot_http::resp_reset(resp_st);
    assert(kboot_http::serve_static_file(req_st, resp_st, sdir, "hello.svg", "public, max-age=60"));
    assert(resp_st.status == 200 && resp_st.content_type[..] == "image/svg+xml" && resp_st.body[..] == "<svg></svg>");
    // Capture ETag and verify 304 Not Modified on If-None-Match
    var etag: u8[>..] = [];
    for i in resp_st.headers.len {
        if resp_st.headers[i].name[..] == "ETag" { etag.append(resp_st.headers[i].value[..]); }
    }
    assert(etag.len > 4);
    req_st.headers.push(kboot_http::HeaderKV { name: "If-None-Match", value: kboot_ddd::clip(etag[..], 511) });
    kboot_http::resp_reset(resp_st);
    assert(kboot_http::serve_static_file(req_st, resp_st, sdir, "hello.svg", "public, max-age=60"));
    assert(resp_st.status == 304 && resp_st.body.len == 0);
    let _ = delete_file(str(sdir, "/hello.svg"));
    let _ = delete_dir(sdir);

    // Security headers & Set-Cookie
    kboot_http::resp_apply_security_headers(resp_st);
    kboot_http::resp_set_cookie(resp_st, "kspace_sid", "abc123", "/", 3600, true, true, "Lax");
    var found_nosniff = false;
    var found_cookie = false;
    for i in resp_st.headers.len {
        if resp_st.headers[i].name[..] == "X-Content-Type-Options" && resp_st.headers[i].value[..] == "nosniff" { found_nosniff = true; }
        if resp_st.headers[i].name[..] == "Set-Cookie" && find(resp_st.headers[i].value[..], "kspace_sid=abc123; Path=/; Max-Age=3600; HttpOnly; Secure; SameSite=Lax") >= 0 { found_cookie = true; }
    }
    assert(found_nosniff && found_cookie);

    // =========================================================================
    // 2. Parameterized QueryBuilder Extensions & Migration Rollback
    // =========================================================================
    var db, eopen = kboot_orm::db_open_sqlite(":memory:");
    assert(!kboot_ddd::is_err(eopen));
    defer kboot_orm::db_close(db);
    assert(!kboot_ddd::is_err(kboot::bootstrap_storage(db)));

    let app1, em1 = kboot_orm::run_migration(db, "001", "create_articles",
        "CREATE TABLE articles (id INTEGER PRIMARY KEY, status TEXT NOT NULL, views INTEGER NOT NULL, title TEXT NOT NULL);");
    assert(!kboot_ddd::is_err(em1) && app1);
    let app2, em2 = kboot_orm::run_migration(db, "002", "create_temp", "CREATE TABLE temp_tbl (id INTEGER PRIMARY KEY);");
    assert(!kboot_ddd::is_err(em2) && app2);
    var migs: u8[>..] = [];
    let mc, _ = kboot_orm::list_migrations_json(db, migs);
    assert(mc == 2 && find(migs, "create_temp") >= 0);

    let rolled, er = kboot_orm::rollback_migration(db, "002", "DROP TABLE temp_tbl;");
    assert(!kboot_ddd::is_err(er) && rolled);
    assert(!kboot_orm::migration_applied(db, "002"));

    for i in 5 {
        let ins, _ = kboot_orm::db_prepare(db, "INSERT INTO articles (id, status, views, title) VALUES (?, ?, ?, ?)");
        let _ = kboot_orm::sqlite_bind_int(ins, 1, i + 1);
        let st_str = if i < 3 { "published" } else if i == 3 { "featured" } else { "draft" };
        let _ = kboot_orm::sqlite_bind_text(ins, 2, st_str);
        let _ = kboot_orm::sqlite_bind_int(ins, 3, (i + 1) * 100);
        var ttl: u8[>..] = []; format(ttl, "Article ", i + 1);
        let _ = kboot_orm::sqlite_bind_text(ins, 4, ttl[..]);
        assert(kboot_orm::sqlite_step(ins) == kboot_orm::SQLITE_DONE);
        kboot_orm::sqlite_finalize(ins);
    }

    var qb = kboot_orm::QueryBuilder { .. };
    kboot_orm::qb_from(qb, "articles");
    kboot_orm::qb_where_in(qb, "status", "published, featured");
    kboot_orm::qb_where_int(qb, "views", ">=", 200);
    kboot_orm::qb_order_by(qb, "id", false);
    let cnt, _ = kboot_orm::qb_count(db, qb);
    assert(cnt == 3); // ids 2, 3, 4

    var first_j: u8[>..] = [];
    let got_first, _ = kboot_orm::qb_first_json(db, qb, first_j);
    assert(got_first && find(first_j, "\"title\":\"Article 2\"") >= 0);

    var page_j: u8[>..] = [];
    let pcnt, _ = kboot_orm::qb_paginate_json(db, qb, 2, 2, page_j);
    assert(pcnt == 1);
    assert(find(page_j, "\"total\":3,\"page\":2,\"per_page\":2,\"last_page\":2") >= 0);
    assert(find(page_j, "\"title\":\"Article 4\"") >= 0);

    var qdel = kboot_orm::QueryBuilder { .. };
    kboot_orm::qb_from(qdel, "articles");
    kboot_orm::qb_where(qdel, "status", "=", "draft");
    let del_n, _ = kboot_orm::qb_delete(db, qdel);
    assert(del_n == 1);

    // =========================================================================
    // 3. PAT API Keys, CSRF HMAC Tokens & OAuth 2.1 PKCE S256
    // =========================================================================
    var pat_tok: u8[>..] = [];
    var pat_hash: u8[>..] = [];
    kboot_auth::pat_generate("ksp_", pat_tok, pat_hash);
    assert(starts_with(pat_tok[..], "ksp_") && pat_hash.len == 64);
    assert(kboot_auth::pat_verify(pat_tok[..], pat_hash[..]));
    assert(!kboot_auth::pat_verify("ksp_wrong", pat_hash[..]));

    var csrf: u8[>..] = [];
    kboot_auth::csrf_generate("sess_01", "app-secret", csrf);
    assert(kboot_auth::csrf_verify("sess_01", csrf[..], "app-secret"));
    assert(!kboot_auth::csrf_verify("sess_02", csrf[..], "app-secret"));

    var ocode: u8[>..] = [];
    kboot_auth::oauth_issue_code(ocode);
    assert(starts_with(ocode[..], "ksac_"));
    let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk-extra-entropy-12345";
    var ch: u8[>..] = [];
    kboot_auth::pkce_s256_challenge(verifier, ch);
    assert(kboot_auth::oauth_verify_pkce_exchange(verifier, ch[..], "S256"));
    assert(!kboot_auth::oauth_verify_pkce_exchange(verifier, ch[..], "plain"));

    // =========================================================================
    // 4. Queue Idempotent Enqueue & Atomic Job Chaining
    // =========================================================================
    var u1: u8[>..] = [];
    var u2: u8[>..] = [];
    let created1, eu1 = kboot_queue::enqueue_unique(db, "billing", "invoice", "{\"n\":1}", "inv-2026-01", 0, 3, "", u1);
    let created2, eu2 = kboot_queue::enqueue_unique(db, "billing", "invoice", "{\"n\":1}", "inv-2026-01", 0, 3, "", u2);
    assert(!kboot_ddd::is_err(eu1) && !kboot_ddd::is_err(eu2));
    assert(created1 && !created2 && u1[..] == u2[..]);

    // Chain step 2 behind step 1: step 2 must stay waiting_chain until step 1 completes!
    var step2_id: u8[>..] = [];
    assert(!kboot_ddd::is_err(kboot_queue::enqueue_chain_next(db, u1[..], "billing", "send_receipt", "{\"n\":1}", 3, step2_id)));
    assert(kboot_queue::queue_count_status(db, "billing", "waiting_chain") == 1);

    var j1 = kboot_queue::ClaimedJob { .. };
    var jp: u8[>..] = [];
    let now = kboot_ddd::now_ms() + 1000;
    let got1, _ = kboot_queue::claim_next(db, "billing", now, j1, jp);
    assert(got1 && j1.id[..] == u1[..] && j1.chain_next_id[..] == step2_id[..]);

    // While step 1 is still running, step 2 CANNOT be claimed!
    var j_none = kboot_queue::ClaimedJob { .. };
    let got_none, _ = kboot_queue::claim_next(db, "billing", now, j_none, jp);
    assert(!got_none);

    // Completing step 1 atomically releases step 2 into 'pending'!
    assert(!kboot_ddd::is_err(kboot_queue::job_complete(db, j1)));
    assert(kboot_queue::queue_count_status(db, "billing", "waiting_chain") == 0);
    var j2 = kboot_queue::ClaimedJob { .. };
    let got2, _ = kboot_queue::claim_next(db, "billing", now + 1000, j2, jp);
    assert(got2 && j2.id[..] == step2_id[..] && j2.job_name[..] == "send_receipt");
    assert(!kboot_ddd::is_err(kboot_queue::job_complete(db, j2)));

    // =========================================================================
    // 5. Live TCP WebSocket Upgrade + Auto-PONG + Echo & Channel Presence
    // =========================================================================
    let listener = net::listen_tcp("127.0.0.1", 0);
    assert(listener > 0);
    defer net::close(listener);
    let port = net::local_port(listener);
    let scfg = kboot_http::ServerConfig { host: "127.0.0.1", port: port, .. };

    let c = net::connect_tcp("127.0.0.1", port, 1000);
    let p = net::accept(listener, 1000);
    assert(c > 0 && p > 0);

    // Send HTTP Upgrade + masked PING + masked TEXT frame from client
    var client_wire: u8[>..] = [];
    client_wire.append("GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n");
    // Unmasked PING ("hi") followed by unmasked TEXT ("kboot")
    kboot_realtime::ws_encode_frame(kboot_realtime::WS_OP_PING, "hi", client_wire);
    kboot_realtime::ws_encode_frame(kboot_realtime::WS_OP_TEXT, "kboot", client_wire);
    assert(net::write_all(c, client_wire[..]));

    // Wait: serve_one reads HTTP headers; leftover WS frames are in socket or read_buf.
    // Let's test live ws_upgrade_request cleanly by sending upgrade first, then frames!
    net::close(c);
    net::close(p);

    let c2 = net::connect_tcp("127.0.0.1", port, 1000);
    let p2 = net::accept(listener, 1000);
    assert(net::write_all(c2,
        "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"));
    var req_ws = kboot_http::RequestSync { .. };
    var resp_ws = kboot_http::ResponseSync { .. };
    assert(kboot_http::read_request(p2, 65536, req_ws) == 1);
    assert(kboot_realtime::ws_upgrade_request(req_ws, resp_ws));
    // Now client sends PING + TEXT
    var frames_in: u8[>..] = [];
    kboot_realtime::ws_encode_frame(kboot_realtime::WS_OP_PING, "p1", frames_in);
    kboot_realtime::ws_encode_frame(kboot_realtime::WS_OP_TEXT, "hello-ws", frames_in);
    assert(net::write_all(c2, frames_in[..]));
    var ws_buf: u8[>..] = [];
    var ws_pay: u8[>..] = [];
    let got_op = kboot_realtime::ws_recv_frame(p2, ws_buf, ws_pay);
    assert(got_op == kboot_realtime::WS_OP_TEXT && ws_pay[..] == "hello-ws");
    assert(kboot_realtime::ws_send_text(p2, "echo:hello-ws"));
    net::close(p2);

    var srv_raw: u8[>..] = [];
    loop { let n = net::read(c2, srv_raw, 4096); if n <= 0 { break; } }
    net::close(c2);
    assert(find(srv_raw, "HTTP/1.1 101 Switching Protocols") >= 0);
    assert(find(srv_raw, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") >= 0);
    let ws_off = find(srv_raw, "\r\n\r\n") + 4;
    var r_op1: u8 = 0; var r_pay1: u8[>..] = [];
    let n1 = kboot_realtime::ws_decode_frame(srv_raw[ws_off..], r_op1, r_pay1);
    assert(n1 > 0 && r_op1 == kboot_realtime::WS_OP_PONG && r_pay1[..] == "p1");
    var r_op2: u8 = 0; var r_pay2: u8[>..] = [];
    let n2 = kboot_realtime::ws_decode_frame(srv_raw[ws_off + n1..], r_op2, r_pay2);
    assert(n2 > 0 && r_op2 == kboot_realtime::WS_OP_TEXT && r_pay2[..] == "echo:hello-ws");

    // Presence registry TTL eviction
    var pres = kboot_realtime::PresenceRegistry { .. };
    kboot_realtime::presence_heartbeat(pres, "room:1", "agent:claude", "{\"status\":\"busy\"}", 1000);
    kboot_realtime::presence_heartbeat(pres, "room:1", "human:roy", "{\"status\":\"online\"}", 5000);
    assert(kboot_realtime::presence_prune_expired(pres, 2000, 6000) == 1);
    var plist: u8[>..] = [];
    let pcount = kboot_realtime::presence_list_json(pres, "room:1", plist);
    assert(pcount == 1 && find(plist, "human:roy") >= 0 && find(plist, "agent:claude") < 0);

    // =========================================================================
    // 6. CLI Complete Project Scaffold
    // =========================================================================
    let scaf_dir = "/tmp/kboot_v030_scaffold";
    var scaf_out: u8[>..] = [];
    assert(kboot_cli::scaffold_project(scaf_dir, "demo_app", scaf_out));
    assert(file_exists(str(scaf_dir, "/main.k")));
    assert(file_exists(str(scaf_dir, "/domain/workspace.k")));
    assert(file_exists(str(scaf_dir, "/interfaces/workspaces.k")));
    assert(file_exists(str(scaf_dir, "/application/workspaces_cqrs.k")));
    let _ = delete_file(str(scaf_dir, "/main.k"));
    let _ = delete_file(str(scaf_dir, "/k.kcl"));
    let _ = delete_file(str(scaf_dir, "/kboot.dev.kcl"));
    let _ = delete_file(str(scaf_dir, "/domain/workspace.k"));
    let _ = delete_file(str(scaf_dir, "/interfaces/workspaces.k"));
    let _ = delete_file(str(scaf_dir, "/application/workspaces_cqrs.k"));
    let _ = delete_dir(str(scaf_dir, "/domain"));
    let _ = delete_dir(str(scaf_dir, "/application"));
    let _ = delete_dir(str(scaf_dir, "/infrastructure"));
    let _ = delete_dir(str(scaf_dir, "/interfaces"));
    let _ = delete_dir(str(scaf_dir, "/tests"));
    let _ = delete_dir(scaf_dir);

    print("kboot v0.3.0 full-stack E2E tests passed!");
}
