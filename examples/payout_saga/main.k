// Mini-Project 3: Durable Payout Saga, Job Queue & Microservices Mesh Service
// Showcases: kboot-ddd (checked Money, CAS AggregateMeta, UnitOfWork),
//            kboot-auth (HS256 JWT + key rotation, hash-only API keys, HMAC webhook signing),
//            kboot-queue (@Job, @Scheduled, enqueue_unique, enqueue_chain_next),
//            kboot-workflow (@WorkflowDef, memoized wf_step, atomic signals, Saga compensation),
//            kboot-mesh (@Service, ServiceRegistry, CircuitBreaker, cross-process Idempotency-Key).

import std;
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
import kboot_workflow;
import kboot_mesh;

@Service("payout-saga", "0.7.0")
struct PayoutCtx {
    db: Db,
    primary_jwt_secret: u8[..63] = "payout-key-v2",
    previous_jwt_secret: u8[..63] = "payout-key-v1",
    webhook_secret: u8[..63] = "whsec-payout-demo",
    cb: CircuitBreaker,
    settled_count: i64 = 0,
    compensated_count: i64 = 0,
}

struct StartPayoutInput {
    @Required
    merchant_id: u8[..63] = "",
    @Range(100, 100000000)
    amount_cents: i64 = 0,
    @OneOf("USD,EUR,CNY")
    currency: u8[..7] = "USD",
}

struct ApproveSignalInput {
    @Required
    workflow_id: u8[..63] = "",
    @Required
    approver: u8[..63] = "",
    approved: bool = true,
}

// Durable 3-step Async Saga Workflow: Reserve Funds -> Wait Compliance Signal -> Settle (or Compensate)
@WorkflowDef("merchant_payout", 1)
async fn kboot_workflows::merchant_payout(db: Db, ctx: const PayoutCtx&, workflow_id: const u8[:]) -> bool {
    let _ = ctx;
    await yield_now();
    var reserve_out: u8[>..] = [];
    let ok_res = kboot_workflow::wf_step(db, workflow_id, "reserve_funds", reserve_out) { out =>
        out.append("{\"reserved\":true}");
        true
    };
    if !ok_res { return false; }

    var sig_payload: u8[>..] = [];
    if !kboot_workflow::wf_wait_signal(db, workflow_id, "compliance.decision", sig_payload) {
        return false; // Safely parked in 'waiting_signal'; survives process restarts
    }

    if find(sig_payload, "\"approved\":false") >= 0 {
        let _ = kboot_workflow::wf_mark_compensated(db, workflow_id, "reserve_funds");
        let _ = kboot_workflow::wf_fail(db, workflow_id, "rejected_by_compliance");
        return false;
    }

    var settle_out: u8[>..] = [];
    let ok_set = kboot_workflow::wf_step(db, workflow_id, "wire_transfer", settle_out) { out =>
        out.append("{\"settled\":true}");
        true
    };
    if !ok_set {
        let _ = kboot_workflow::wf_mark_compensated(db, workflow_id, "reserve_funds");
        let _ = kboot_workflow::wf_fail(db, workflow_id, "wire_transfer_failed");
        return false;
    }

    let _ = kboot_workflow::wf_complete(db, workflow_id, settle_out[..]);
    return true;
}

@Job("payouts", 3)
async fn kboot_jobs::emit_receipt(db: Db, ctx: const PayoutCtx&, job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db; let _ = ctx; let _ = job_id; let _ = payload;
    await yield_now();
    return true;
}

@Job("payouts", 3)
async fn kboot_jobs::notify_webhook(db: Db, ctx: const PayoutCtx&, job_id: const u8[:], payload: const u8[:]) -> bool {
    let _ = db;
    await yield_now();
    var sig: u8[>..] = [];
    kboot_mesh::webhook_sign(job_id, payload, ctx.webhook_secret[..], sig);
    return true;
}

@Scheduled("*/15 * * * *", "reconcile_payouts")
async fn kboot_jobs::reconcile_payouts(db: Db, ctx: const PayoutCtx&, now_ms: i64) {
    let _ = ctx;
    await yield_now();
    let _ = kboot::maintenance_tick(db, "payouts", now_ms);
}

@Post("/v1/payouts")
@RequireAuth
@OpenApi("Start idempotent durable payout Saga workflow", "Payouts")
async fn kboot_routes::start_payout(ctx: const PayoutCtx&, req: Request&, resp: Response&) {
    await yield_now();
    var input = StartPayoutInput { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    // Checked Money arithmetic ensures valid currency & overflow safety
    let money, ok_m = kboot_ddd::money_new(input.amount_cents, input.currency[..]);
    if !ok_m { let _ = resp.error(kboot_ddd::err_validation("currency", "invalid currency")); return; }
    let _ = money;

    var raw_body: u8[>..] = [];
    let _ = kboot_http::req_body_copy(req, raw_body);

    // Cross-process Idempotency-Key check
    let idem_key = req.header("Idempotency-Key");
    var cached_status: i32 = 0;
    var cached_body: u8[>..] = [];
    var lease_epoch: i64 = 0;
    if idem_key.len > 0 {
        var req_hash: u8[>..] = [];
        kboot_auth::sha256_hex(raw_body[..], req_hash);
        let st, err = kboot_mesh::idempotency_begin_fenced(
            ctx.db, idem_key, req_hash[..], kboot_ddd::now_ms(), 30000,
            lease_epoch, cached_status, cached_body
        );
        if !err.is_ok() { let _ = resp.error(err); return; }
        if st == kboot_mesh::IDEM_REPLAY { let _ = resp.json(cached_status, cached_body[..]); return; }
        if st == kboot_mesh::IDEM_CONFLICT { let _ = resp.error(kboot_ddd::err_validation("Idempotency-Key", "payload hash mismatch")); return; }
        if st == kboot_mesh::IDEM_IN_PROGRESS { let _ = resp.error(kboot_ddd::err_conflict("in_progress", "request already executing")); return; }
    }

    var wf_id: u8[>..] = [];
    let werr = kboot_workflow::wf_start(ctx.db, "merchant_payout", input.merchant_id[..], raw_body[..], wf_id);
    if !werr.is_ok() { let _ = resp.error(werr); return; }
    let _ = await kboot_workflow::dispatch_workflow(ctx.db, ctx, wf_id[..]);

    // Enqueue parent -> child job chain for receipt + signed webhook
    var parent_id: u8[>..] = [];
    let _, _ = kboot_queue::enqueue_unique(ctx.db, "payouts", "emit_receipt", raw_body[..], wf_id[..], 0, 3, "", parent_id);
    var child_id: u8[>..] = [];
    let _ = kboot_queue::enqueue_chain_next(ctx.db, parent_id[..], "payouts", "notify_webhook", raw_body[..], 3, child_id);

    var out: u8[>..] = [];
    format(out, "{\"workflow_id\":"); json::format_string(out, wf_id[..]);
    format(out, ",\"status\":\"waiting_signal\"}");
    if idem_key.len > 0 {
        let _, _ = kboot_mesh::idempotency_complete_fenced(ctx.db, idem_key, lease_epoch, 202, out[..], kboot_ddd::now_ms());
    }
    let _ = resp.json(202, out[..]);
}

@Post("/v1/payouts/decision")
@RequireAuth
@OpenApi("Deliver compliance approval or rejection signal", "Payouts")
async fn kboot_routes::deliver_decision(ctx: const PayoutCtx&, req: Request&, resp: Response&) {
    await yield_now();
    var input = ApproveSignalInput { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    var sig_json: u8[>..] = [];
    format(sig_json, "{\"approver\":"); json::format_string(sig_json, input.approver[..]);
    format(sig_json, ",\"approved\":", if input.approved { "true" } else { "false" }, "}");

    let derr = kboot_workflow::wf_deliver_signal(ctx.db, input.workflow_id[..], "compliance.decision", sig_json[..]);
    if !derr.is_ok() { let _ = resp.error(derr); return; }
    let _ = await kboot_workflow::dispatch_workflow(ctx.db, ctx, input.workflow_id[..]);

    var st: u8[>..] = [];
    let _ = kboot_workflow::wf_status(ctx.db, input.workflow_id[..], st);
    var out: u8[>..] = [];
    format(out, "{\"workflow_id\":"); json::format_string(out, input.workflow_id[..]);
    format(out, ",\"status\":"); json::format_string(out, st[..]);
    out.push('}');
    let _ = resp.json(200, out[..]);
}

@AuthGuard
async fn kboot_middleware::check_rotated_jwt(ctx: const PayoutCtx&, req: Request&, resp: Response&, min_role: const u8[:]) -> bool {
    let _ = min_role;
    await yield_now();
    let tok = req.bearer_token();
    var claims: u8[>..] = [];
    if tok.len == 0 || !kboot_auth::jwt_verify_hs256_rotated(
        tok, ctx.primary_jwt_secret[..], ctx.previous_jwt_secret[..], kboot_ddd::now_sec(), claims
    ) {
        let _ = resp.error(kboot_ddd::err_unauthorized("invalid bearer token"));
        return false;
    }
    return true;
}

fn main() {
    var app = kboot::configure("PayoutSaga", "0.7.0");
    let _ = app.with_db("payout_saga.db").with_port(8020);

    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 { exit(1); }
    if !kboot::bootstrap_app(db).is_ok() { exit(1); }

    let _ = kboot_mesh::service_register(db, "payout-saga", "payout-0", "127.0.0.1", app.port, 10000, kboot_ddd::now_ms());
    defer { let _ = kboot_mesh::service_deregister(db, "payout-saga", "payout-0"); };

    let ctx = PayoutCtx {
        db: db,
        cb: CircuitBreaker { failure_threshold: 3, reset_timeout_ms: 2000, half_open_max_probes: 1, success_threshold: 1, .. },
        ..
    };
    exit(kboot::serve_app(app, db, ctx).join());
}
