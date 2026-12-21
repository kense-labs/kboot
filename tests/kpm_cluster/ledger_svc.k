// KBoot v0.6.0 Microservice #1: Ledger Service (deployed as 3 OS processes via ./kpm)
// Exercises multi-process CAS optimistic locking, Idempotency-Key store, DistributedLock,
// Lease-Fenced Job Queue workers, DDD Outbox staging, and HMAC-signed Webhook Inbox.

import std;
import os;
import json;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_auth;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_queue;
import kboot_mesh;

@Service("ledger", "0.6.0")
struct LedgerServiceCtx {
    db: Db,
    instance_id: u8[..63] = "ledger-0",
    port: i32 = 19100,
    webhook_secret: u8[..63] = "mesh-wh-secret",
}

struct SeedAccountReq {
    @Required
    id: u8[..63] = "",
    @Range(0, 1000000000)
    balance_cents: i64 = 0,
}

struct DebitReq {
    @Range(1, 1000000000)
    amount_cents: i64 = 0,
}

struct LockReq {
    @Required
    lock_name: u8[..63] = "",
    @Range(1, 500)
    hold_ms: i64 = 15,
}

struct EnqueueJobReq {
    @Required
    idempotency_key: u8[..63] = "",
    payload: u8[..255] = "{}",
}

struct WebhookMeta {
    event_id: u8[..63] = "",
    event_type: u8[..63] = "",
    signature: u8[..127] = "",
}

fn init_ledger_tables(db: const Db&) -> DomainError {
    return kboot_orm::db_exec(db, """
        CREATE TABLE IF NOT EXISTS ledger_accounts (
            id TEXT PRIMARY KEY,
            balance_cents INTEGER NOT NULL,
            version INTEGER NOT NULL DEFAULT 1,
            updated_at_ms INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS ledger_audit (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            detail TEXT NOT NULL,
            instance_id TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS lock_spans (
            lock_name TEXT NOT NULL,
            epoch INTEGER NOT NULL,
            instance_id TEXT NOT NULL,
            entered_ms INTEGER NOT NULL,
            exited_ms INTEGER NOT NULL,
            PRIMARY KEY (lock_name, epoch)
        );
        """);
}

fn sql_count(db: const Db&, sql: const u8[:]) -> i64 {
    let stmt, err = kboot_orm::db_prepare(db, sql);
    if kboot_ddd::is_err(err) { return -1; }
    defer kboot_orm::sqlite_finalize(stmt);
    if kboot_orm::sqlite_step(stmt) == kboot_orm::SQLITE_ROW {
        return kboot_orm::sqlite_col_int(stmt, 0);
    }
    return 0;
}

// Properly scan top-level JSON object keys to extract the exact raw `"payload"` value span for HMAC verification.
fn extract_raw_payload(body: const u8[:]) -> const u8[:] {
    var i: i64 = 0;
    while i < body.len && (body[i] == ' ' || body[i] == '\t' || body[i] == '\r' || body[i] == '\n') { i += 1; }
    if i >= body.len || body[i] != '{' { return ""; }
    i += 1;
    while i < body.len {
        while i < body.len && (body[i] == ' ' || body[i] == '\t' || body[i] == '\r' || body[i] == '\n' || body[i] == ',') { i += 1; }
        if i >= body.len || body[i] == '}' { return ""; }
        if body[i] != '"' { return ""; }
        let k_start = i + 1;
        i += 1;
        while i < body.len && body[i] != '"' {
            if body[i] == '\\' && i + 1 < body.len { i += 2; continue; }
            i += 1;
        }
        if i >= body.len { return ""; }
        let key = body[k_start..i];
        i += 1;
        while i < body.len && (body[i] == ' ' || body[i] == '\t' || body[i] == '\r' || body[i] == '\n') { i += 1; }
        if i >= body.len || body[i] != ':' { return ""; }
        i += 1;
        while i < body.len && (body[i] == ' ' || body[i] == '\t' || body[i] == '\r' || body[i] == '\n') { i += 1; }
        if i >= body.len { return ""; }
        let v_start = i;
        // Skip one balanced JSON value
        if body[i] == '{' || body[i] == '[' {
            var depth: i32 = 0;
            var in_str = false;
            while i < body.len {
                let c = body[i];
                if in_str {
                    if c == '\\' && i + 1 < body.len { i += 2; continue; }
                    if c == '"' { in_str = false; }
                } else {
                    if c == '"' { in_str = true; }
                    else if c == '{' || c == '[' { depth += 1; }
                    else if c == '}' || c == ']' {
                        depth -= 1;
                        if depth == 0 { i += 1; break; }
                    }
                }
                i += 1;
            }
            if depth != 0 { return ""; }
        } else if body[i] == '"' {
            i += 1;
            while i < body.len && body[i] != '"' {
                if body[i] == '\\' && i + 1 < body.len { i += 2; continue; }
                i += 1;
            }
            if i >= body.len { return ""; }
            i += 1;
        } else {
            while i < body.len && body[i] != ',' && body[i] != '}' && body[i] != ' ' && body[i] != '\t' && body[i] != '\r' && body[i] != '\n' {
                i += 1;
            }
        }
        if key == "payload" { return body[v_start..i]; }
    }
    return "";
}

@PostSync("/v1/accounts/seed")
fn kboot_routes::seed_account(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    var input = SeedAccountReq { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }
    let now = kboot_ddd::now_ms();
    let stmt, err = kboot_orm::db_prepare(ctx.db, """
        INSERT INTO ledger_accounts (id, balance_cents, version, updated_at_ms)
        VALUES (?, ?, 1, ?)
        ON CONFLICT(id) DO UPDATE SET
            balance_cents = excluded.balance_cents,
            version = 1,
            updated_at_ms = excluded.updated_at_ms
        """);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    let _ = kboot_orm::sqlite_bind_text(stmt, 1, input.id[..]);
    let _ = kboot_orm::sqlite_bind_int(stmt, 2, input.balance_cents);
    let _ = kboot_orm::sqlite_bind_int(stmt, 3, now);
    let rc_s = kboot_orm::sqlite_step(stmt);
    kboot_orm::sqlite_finalize(stmt);
    if rc_s != kboot_orm::SQLITE_DONE {
        kboot_http::resp_error(resp, kboot_ddd::err_infra("seed_failed", "failed seeding ledger account"));
        return;
    }

    var out: u8[>..] = [];
    format(out, "{\"id\":"); json::format_string(out, input.id[..]);
    format(out, ",\"balance_cents\":", input.balance_cents, ",\"version\":1,\"instance\":");
    json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

@GetSync("/v1/accounts/{id}")
fn kboot_routes::get_account(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    let id = kboot_http::req_param(req, "id");
    let stmt, err = kboot_orm::db_prepare(ctx.db,
        "SELECT balance_cents, version FROM ledger_accounts WHERE id = ? LIMIT 1");
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    defer kboot_orm::sqlite_finalize(stmt);
    let _ = kboot_orm::sqlite_bind_text(stmt, 1, id);
    if kboot_orm::sqlite_step(stmt) != kboot_orm::SQLITE_ROW {
        kboot_http::resp_error(resp, kboot_ddd::err_not_found("account", id));
        return;
    }
    let bal = kboot_orm::sqlite_col_int(stmt, 0);
    let ver = kboot_orm::sqlite_col_int(stmt, 1);
    var out: u8[>..] = [];
    format(out, "{\"id\":"); json::format_string(out, id);
    format(out, ",\"balance_cents\":", bal, ",\"version\":", ver, ",\"instance\":");
    json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

@PostSync("/v1/accounts/{id}/debit")
fn kboot_routes::debit_account(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    let id = kboot_http::req_param(req, "id");
    var input = DebitReq { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    let now = kboot_ddd::now_ms();
    let idem_hdr = kboot_http::req_header(req, "Idempotency-Key");
    var scope_key: u8[>..] = [];
    var has_idem = false;
    var idem_epoch: i64 = 0;

    if idem_hdr.len > 0 {
        format(scope_key, "debit:", id, ":", idem_hdr);
        var req_hash: u8[>..] = [];
        kboot_auth::sha256_hex(req.body[..], req_hash);
        var cached_st: i32 = 0;
        var cached_body: u8[>..] = [];
        let res, ierr = kboot_mesh::idempotency_begin_fenced(ctx.db, scope_key[..], req_hash[..], now, 60000, idem_epoch, cached_st, cached_body);
        if kboot_ddd::is_err(ierr) { kboot_http::resp_error(resp, ierr); return; }
        if res == kboot_mesh::IDEM_CONFLICT {
            kboot_http::resp_json(resp, 422, "{\"error\":\"idempotency_conflict\"}");
            return;
        }
        if res == kboot_mesh::IDEM_REPLAY {
            kboot_http::resp_json(resp, cached_st, cached_body[..]);
            return;
        }
        if res == kboot_mesh::IDEM_IN_PROGRESS {
            kboot_http::resp_json(resp, 409, "{\"error\":\"idempotency_in_progress\"}");
            return;
        }
        has_idem = true;
    }

    // Step 1: Load aggregate state outside write tx (real-world Optimistic Concurrency Control window)
    let sel, es = kboot_orm::db_prepare(ctx.db,
        "SELECT balance_cents, version FROM ledger_accounts WHERE id = ? LIMIT 1");
    if kboot_ddd::is_err(es) {
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_error(resp, es);
        return;
    }
    let _ = kboot_orm::sqlite_bind_text(sel, 1, id);
    if kboot_orm::sqlite_step(sel) != kboot_orm::SQLITE_ROW {
        kboot_orm::sqlite_finalize(sel);
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_error(resp, kboot_ddd::err_not_found("account", id));
        return;
    }
    let loaded_bal = kboot_orm::sqlite_col_int(sel, 0);
    let loaded_ver = kboot_orm::sqlite_col_int(sel, 1);
    kboot_orm::sqlite_finalize(sel);

    if loaded_bal < input.amount_cents {
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_json(resp, 400, "{\"error\":\"insufficient_funds\"}");
        return;
    }

    // Yield 2ms when unguarded so concurrent OS processes overlap on loaded_ver and truly stress CAS!
    if !has_idem { sleep_ms(2); }

    var meta = kboot_ddd::aggregate_reconstitute(id, loaded_ver, now, now, 0);
    kboot_ddd::aggregate_touch(meta);

    // Step 2: Atomic CAS version + balance update + DDD Outbox staging inside BEGIN IMMEDIATE
    let eb = kboot_orm::db_begin(ctx.db);
    if kboot_ddd::is_err(eb) {
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_error(resp, eb);
        return;
    }

    let cas_err = kboot_orm::db_cas_version(ctx.db, "ledger_accounts", meta);
    if kboot_ddd::is_err(cas_err) {
        let _ = kboot_orm::db_rollback(ctx.db);
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_json(resp, 409, "{\"error\":\"concurrency_conflict\"}");
        return;
    }

    let new_bal = loaded_bal - input.amount_cents;
    let upd, eu = kboot_orm::db_prepare(ctx.db,
        "UPDATE ledger_accounts SET balance_cents = ? WHERE id = ? AND balance_cents >= ?");
    if kboot_ddd::is_err(eu) {
        let _ = kboot_orm::db_rollback(ctx.db);
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_error(resp, eu);
        return;
    }
    let _ = kboot_orm::sqlite_bind_int(upd, 1, new_bal);
    let _ = kboot_orm::sqlite_bind_text(upd, 2, id);
    let _ = kboot_orm::sqlite_bind_int(upd, 3, input.amount_cents);
    let _ = kboot_orm::sqlite_step(upd);
    kboot_orm::sqlite_finalize(upd);
    if kboot_orm::sqlite_changes(ctx.db.handle) == 0 {
        let _ = kboot_orm::db_rollback(ctx.db);
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_json(resp, 400, "{\"error\":\"insufficient_funds\"}");
        return;
    }

    // Stage transactional Outbox domain event atomically with the debit!
    var uow = kboot_ddd::UnitOfWork { .. };
    let _ = kboot_ddd::uow_begin(uow);
    var evs = kboot_ddd::EventCollector { .. };
    let trace_hdr = kboot_http::req_header(req, "X-Trace-Id");
    let corr = kboot_ddd::CorrelationContext {
        correlation_id: kboot_ddd::clip(if trace_hdr.len > 0 { trace_hdr } else { "trace-local" }, 63),
        ..
    };
    var ev_payload: u8[>..] = [];
    format(ev_payload, "{\"account_id\":"); json::format_string(ev_payload, id);
    format(ev_payload, ",\"debited\":", input.amount_cents, ",\"balance_cents\":", new_bal, ",\"version\":", meta.version, "}");
    let _ = kboot_ddd::collector_record(evs, "ledger.debited", "Account", meta, corr, ev_payload[..]);
    let _ = kboot_ddd::uow_stage_events(uow, evs);
    let _, eout = kboot_orm::flush_uow_outbox(ctx.db, uow);
    if kboot_ddd::is_err(eout) {
        let _ = kboot_orm::db_rollback(ctx.db);
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_error(resp, eout);
        return;
    }

    var body: u8[>..] = [];
    format(body, "{\"ok\":true,\"id\":"); json::format_string(body, id);
    format(body, ",\"balance_cents\":", new_bal, ",\"version\":", meta.version, ",\"instance\":");
    json::format_string(body, ctx.instance_id[..]);
    body.push('}');

    // Finalize fenced Idempotency-Key atomically inside the SAME debit transaction!
    if has_idem {
        let comp_ok, ecomp = kboot_mesh::idempotency_complete_fenced(ctx.db, scope_key[..], idem_epoch, 200, body[..], kboot_ddd::now_ms());
        if kboot_ddd::is_err(ecomp) || !comp_ok {
            let _ = kboot_orm::db_rollback(ctx.db);
            kboot_http::resp_json(resp, 409, "{\"error\":\"idempotency_lease_lost\"}");
            return;
        }
    }

    let ec = kboot_orm::db_commit(ctx.db);
    if kboot_ddd::is_err(ec) {
        if has_idem { let _ = kboot_mesh::idempotency_abort_fenced(ctx.db, scope_key[..], idem_epoch); }
        kboot_http::resp_error(resp, ec);
        return;
    }
    kboot_ddd::aggregate_mark_persisted(meta);
    kboot_http::resp_json(resp, 200, body[..]);
}

@PostSync("/v1/locks/critical")
fn kboot_routes::lock_critical(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    var input = LockReq { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    var lock = DistributedLock { .. };
    let acq, err = kboot_orm::lock_acquire(ctx.db, input.lock_name[..], 5000, kboot_ddd::now_ms(), lock);
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }
    if !acq {
        var busy: u8[>..] = [];
        format(busy, "{\"acquired\":false,\"instance\":");
        json::format_string(busy, ctx.instance_id[..]);
        busy.push('}');
        kboot_http::resp_json(resp, 409, busy[..]);
        return;
    }

    let f1 = kboot_orm::lock_fence_check(ctx.db, lock, kboot_ddd::now_ms());
    let entered = kboot_ddd::now_ms();
    sleep_ms(input.hold_ms);
    let exited = kboot_ddd::now_ms();
    var f2 = false;
    if f1 && !kboot_ddd::is_err(kboot_orm::db_begin(ctx.db)) {
        f2 = kboot_orm::lock_fence_check(ctx.db, lock, exited);
        if f2 {
            let ins, ei = kboot_orm::db_prepare(ctx.db,
                "INSERT INTO lock_spans (lock_name, epoch, instance_id, entered_ms, exited_ms) VALUES (?, ?, ?, ?, ?)");
            if !kboot_ddd::is_err(ei) {
                let _ = kboot_orm::sqlite_bind_text(ins, 1, input.lock_name[..]);
                let _ = kboot_orm::sqlite_bind_int(ins, 2, lock.lease_epoch);
                let _ = kboot_orm::sqlite_bind_text(ins, 3, ctx.instance_id[..]);
                let _ = kboot_orm::sqlite_bind_int(ins, 4, entered);
                let _ = kboot_orm::sqlite_bind_int(ins, 5, exited);
                let rci = kboot_orm::sqlite_step(ins);
                kboot_orm::sqlite_finalize(ins);
                if rci == kboot_orm::SQLITE_DONE {
                    let _ = kboot_orm::db_commit(ctx.db);
                } else {
                    let _ = kboot_orm::db_rollback(ctx.db);
                    f2 = false;
                }
            } else {
                let _ = kboot_orm::db_rollback(ctx.db);
                f2 = false;
            }
        } else {
            let _ = kboot_orm::db_rollback(ctx.db);
        }
    }

    let _, _ = kboot_orm::lock_release(ctx.db, lock);

    var out: u8[>..] = [];
    format(out, "{\"acquired\":true,\"epoch\":", lock.lease_epoch, ",\"fenced\":", if f1 && f2 { "true" } else { "false" },
           ",\"entered_ms\":", entered, ",\"exited_ms\":", exited, ",\"instance\":");
    json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

@PostSync("/v1/jobs/enqueue")
fn kboot_routes::enqueue_billing_job(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    var input = EnqueueJobReq { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    var jid: u8[>..] = [];
    let created, err = kboot_queue::enqueue_unique(
        ctx.db, "billing", "process_billing", input.payload[..], input.idempotency_key[..], 0, 3, "", jid
    );
    if kboot_ddd::is_err(err) { kboot_http::resp_error(resp, err); return; }

    var out: u8[>..] = [];
    format(out, "{\"created\":", if created { "true" } else { "false" }, ",\"id\":");
    json::format_string(out, jid[..]);
    format(out, ",\"instance\":"); json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

@JobSync("billing", 3)
fn kboot_jobs::process_billing(db: const Db&, ctx: LedgerServiceCtx&,
                               job: ClaimedJob, payload: const u8[:]) -> DomainError {
    let _ = payload;
    let aid = kboot_ddd::entity_id_new("aud");
    let stmt, err = kboot_orm::db_prepare(db,
        "INSERT INTO ledger_audit (id, kind, detail, instance_id, created_at_ms) VALUES (?, 'job_exec', ?, ?, ?)");
    if kboot_ddd::is_err(err) { return err; }
    let _ = kboot_orm::sqlite_bind_text(stmt, 1, aid.raw[..]);
    let _ = kboot_orm::sqlite_bind_text(stmt, 2, job.id[..]);
    let _ = kboot_orm::sqlite_bind_text(stmt, 3, ctx.instance_id[..]);
    let _ = kboot_orm::sqlite_bind_int(stmt, 4, kboot_ddd::now_ms());
    let rcb = kboot_orm::sqlite_step(stmt);
    kboot_orm::sqlite_finalize(stmt);
    if rcb != kboot_orm::SQLITE_DONE {
        return kboot_ddd::err_infra("audit_insert_failed", "failed writing job_exec audit row");
    }
    return kboot_ddd::ok_err();
}

@PostSync("/v1/webhooks/events")
fn kboot_routes::receive_webhook(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    var meta = WebhookMeta { .. };
    if !kboot_validation::from_json(req.body[..], meta) || meta.event_id.len == 0 {
        kboot_http::resp_json(resp, 400, "{\"error\":\"invalid_envelope\"}");
        return;
    }
    let raw_payload = extract_raw_payload(req.body[..]);
    if !kboot_mesh::webhook_verify(meta.event_id[..], raw_payload, meta.signature[..], ctx.webhook_secret[..]) {
        kboot_http::resp_json(resp, 401, "{\"error\":\"invalid_signature\"}");
        return;
    }

    let now = kboot_ddd::now_ms();
    let eb = kboot_orm::db_begin(ctx.db);
    if kboot_ddd::is_err(eb) { kboot_http::resp_error(resp, eb); return; }
    let accepted, err = kboot_mesh::mesh_inbox_accept(
        ctx.db, meta.event_id[..], meta.event_type[..], "ledger-outbox", raw_payload, now
    );
    if kboot_ddd::is_err(err) {
        let _ = kboot_orm::db_rollback(ctx.db);
        kboot_http::resp_error(resp, err);
        return;
    }

    if accepted {
        let aid = kboot_ddd::entity_id_new("aud");
        let stmt, ei = kboot_orm::db_prepare(ctx.db,
            "INSERT INTO ledger_audit (id, kind, detail, instance_id, created_at_ms) VALUES (?, 'inbox_applied', ?, ?, ?)");
        if kboot_ddd::is_err(ei) {
            let _ = kboot_orm::db_rollback(ctx.db);
            kboot_http::resp_error(resp, ei);
            return;
        }
        let _ = kboot_orm::sqlite_bind_text(stmt, 1, aid.raw[..]);
        let _ = kboot_orm::sqlite_bind_text(stmt, 2, meta.event_id[..]);
        let _ = kboot_orm::sqlite_bind_text(stmt, 3, ctx.instance_id[..]);
        let _ = kboot_orm::sqlite_bind_int(stmt, 4, now);
        let rci = kboot_orm::sqlite_step(stmt);
        kboot_orm::sqlite_finalize(stmt);
        if rci != kboot_orm::SQLITE_DONE {
            let _ = kboot_orm::db_rollback(ctx.db);
            kboot_http::resp_error(resp, kboot_ddd::err_infra("inbox_audit_failed", "failed inserting inbox_applied audit"));
            return;
        }
    }
    let ec = kboot_orm::db_commit(ctx.db);
    if kboot_ddd::is_err(ec) { kboot_http::resp_error(resp, ec); return; }

    var out: u8[>..] = [];
    format(out, "{\"accepted\":", if accepted { "true" } else { "false" }, ",\"event_id\":");
    json::format_string(out, meta.event_id[..]);
    format(out, ",\"instance\":"); json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

@GetSync("/v1/stats")
fn kboot_routes::get_stats(ctx: LedgerServiceCtx&, req: RequestSync&, resp: ResponseSync&) {
    let _ = req;
    let job_total = sql_count(ctx.db, "SELECT COUNT(*) FROM ledger_audit WHERE kind = 'job_exec'");
    let job_distinct = sql_count(ctx.db, "SELECT COUNT(DISTINCT detail) FROM ledger_audit WHERE kind = 'job_exec'");
    let jobs_pending = sql_count(ctx.db, "SELECT COUNT(*) FROM _kboot_jobs WHERE queue = 'billing' AND status != 'completed'");
    let inbox_total = sql_count(ctx.db, "SELECT COUNT(*) FROM ledger_audit WHERE kind = 'inbox_applied'");
    let inbox_distinct = sql_count(ctx.db, "SELECT COUNT(DISTINCT detail) FROM ledger_audit WHERE kind = 'inbox_applied'");
    let ob_pending = sql_count(ctx.db, "SELECT COUNT(*) FROM _kboot_outbox WHERE status = 'pending'");
    let ob_published = sql_count(ctx.db, "SELECT COUNT(*) FROM _kboot_outbox WHERE status = 'published'");
    let lock_count = sql_count(ctx.db, "SELECT COUNT(*) FROM lock_spans");

    var out: u8[>..] = [];
    format(out, "{\"job_exec_total\":", job_total,
           ",\"job_exec_distinct\":", job_distinct,
           ",\"jobs_incomplete\":", jobs_pending,
           ",\"inbox_applied_total\":", inbox_total,
           ",\"inbox_applied_distinct\":", inbox_distinct,
           ",\"outbox_pending\":", ob_pending,
           ",\"outbox_published\":", ob_published,
           ",\"lock_spans\":", lock_count,
           ",\"instance\":");
    json::format_string(out, ctx.instance_id[..]);
    out.push('}');
    kboot_http::resp_json(resp, 200, out[..]);
}

fn ledger_step(app: const kboot::AppSettings&, ctx: LedgerServiceCtx&,
               rl: RateLimiter&, metrics: kboot_config::Metrics&,
               is_tick: bool, req: RequestSync&, resp: ResponseSync&, now: i64) {
    if is_tick {
        let _ = kboot_mesh::service_heartbeat(ctx.db, "ledger", ctx.instance_id[..], 10000, now);
        let _ = kboot::maintenance_tick(ctx.db, "billing", now);
        for _ in 8 {
            let ran, _ = kboot_queue::run_worker_once_sync(ctx.db, ctx, "billing", kboot_ddd::now_ms(), 5000);
            if !ran { break; }
        }
        return;
    }
    kboot::handle_app_request_sync(app, ctx.db, ctx, rl, metrics, req, resp) { c, rq, rs, role =>
        let _ = c; let _ = rq; let _ = rs; let _ = role;
        true
    };
}

fn main() {
    var cfg = kboot_config::Config { .. };
    let proc_num = kboot_config::config_get_int(cfg, "KPM_PROCESS_NUM", 0) as! i32;
    let base_port = kboot_config::config_get_int(cfg, "BASE_PORT", 19100) as! i32;
    let port = base_port + proc_num;

    var dbp: u8[>..] = [];
    kboot_config::config_get(cfg, "DATABASE_PATH", "kpm_race.db", dbp);

    using var db = kboot_orm::db_open_using(dbp[..]);
    if db.handle == 0 { exit(2); }

    let eboot = kboot::bootstrap_app(db);
    if kboot_ddd::is_err(eboot) { exit(3); }
    let eleg = init_ledger_tables(db);
    if kboot_ddd::is_err(eleg) { exit(4); }

    // Support `--init-only` for clean one-shot DB schema creation before spawning cluster workers
    if arg_count() >= 2 {
        var a1: u8[>..] = [];
        arg(1, a1);
        if a1[..] == "--init-only" {
            print("ledger schema initialized");
            return;
        }
    }

    var iid: u8[>..] = [];
    format(iid, "ledger-", proc_num);

    var app = kboot::configure("ledger-svc", "0.6.0");
    app.host = "127.0.0.1";
    app.port = port;
    app.db_path = kboot_ddd::clip(dbp[..], 255);

    let _ = kboot_mesh::service_register(db, "ledger", iid[..], "127.0.0.1", port, 10000, kboot_ddd::now_ms());
    defer { let _ = kboot_mesh::service_deregister(db, "ledger", iid[..]); };

    var ctx = LedgerServiceCtx {
        db: db,
        instance_id: kboot_ddd::clip(iid[..], 63),
        port: port,
        webhook_secret: "mesh-wh-secret",
    };
    var rl = RateLimiter { .. };
    var metrics = kboot_config::Metrics { .. };

    let rc = kboot::serve_forever(app, 80) { is_tick, req, resp, now =>
        ledger_step(app, ctx, rl, metrics, is_tick, req, resp, now);
    };
    exit(rc);
}
