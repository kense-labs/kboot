// Integration test for Mini-Project 3: Durable Payout Saga, Queue Chains & Mesh
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_auth;
import kboot_orm;
import kboot_queue;
import kboot_workflow;
import kboot_mesh;

struct PayoutCtx {
    db: Db,
    settled_ptr: u64 = 0,
    compensated_ptr: u64 = 0,
}

@WorkflowDef("merchant_payout", 1)
async fn kboot_workflows::merchant_payout(db: Db, ctx: const PayoutCtx&, workflow_id: const u8[:]) -> bool {
    await yield_now();
    var r_out: u8[>..] = [];
    let ok_r = kboot_workflow::wf_step(db, workflow_id, "reserve_funds", r_out) { out =>
        out.append("{\"ok\":true}");
        true
    };
    if !ok_r {
        return false;
    }
    var sig: u8[>..] = [];
    if !kboot_workflow::wf_wait_signal(db, workflow_id, "compliance.decision", sig) {
        return false;
    }
    if find(sig, "\"approved\":false") >= 0 {
        let _ = kboot_workflow::wf_mark_compensated(db, workflow_id, "reserve_funds");
        let _ = kboot_workflow::wf_fail(db, workflow_id, "rejected");
        if ctx.compensated_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.compensated_ptr, 1); }
        return false;
    }
    let _ = kboot_workflow::wf_complete(db, workflow_id, sig[..]);
    if ctx.settled_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.settled_ptr, 1); }
    return true;
}

async fn run_payout_tests() -> bool {
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0);
    assert(kboot::bootstrap_app(db).is_ok());

    let settled_ptr = ffi::alloc(8);
    let comp_ptr = ffi::alloc(8);
    assert(settled_ptr != 0 && comp_ptr != 0);
    defer { ffi::free(settled_ptr); ffi::free(comp_ptr); };
    ffi::atomic_store_i64(settled_ptr, 0);
    ffi::atomic_store_i64(comp_ptr, 0);
    let ctx = PayoutCtx { db: db, settled_ptr: settled_ptr, compensated_ptr: comp_ptr };

    // 1. Checked Money + Zero-Downtime JWT Key Rotation + Hash-Only API Keys
    let m1, ok1 = kboot_ddd::money_new(25000, "USD");
    let m2, ok2 = kboot_ddd::money_new(5000, "USD");
    assert(ok1 && ok2);
    let msum, em = kboot_ddd::money_add(m1, m2);
    assert(em.is_ok() && msum.amount_minor == 30000);

    var tok_old: u8[>..] = [];
    kboot_auth::jwt_sign_hs256("{\"sub\":\"ops_1\",\"exp\":9999999999}", "payout-key-v1", tok_old);
    var claims: u8[>..] = [];
    assert(kboot_auth::jwt_verify_hs256_rotated(tok_old[..], "payout-key-v2", "payout-key-v1", 1000, claims));

    var raw_key: u8[>..] = [];
    var key_hash: u8[>..] = [];
    kboot_auth::api_key_generate("kb_live", raw_key, key_hash);
    assert(kboot_auth::api_key_verify(raw_key[..], key_hash[..]));

    // 2. Async Durable Workflow: Approved Settlement Path
    var wf1: u8[>..] = [];
    assert(kboot_workflow::wf_start(db, "merchant_payout", "m_acme", "{\"amount\":30000}", wf1).is_ok());
    let f1 = await kboot_workflow::dispatch_workflow(db, ctx, wf1[..]);
    assert(!f1 && ffi::atomic_load_i64(settled_ptr) == 0);
    assert(kboot_workflow::wf_deliver_signal(db, wf1[..], "compliance.decision", "{\"approved\":true}").is_ok());
    let f2 = await kboot_workflow::dispatch_workflow(db, ctx, wf1[..]);
    assert(f2 && ffi::atomic_load_i64(settled_ptr) == 1);

    // 3. Async Durable Workflow: Rejected -> Saga Compensation Path
    var wf2: u8[>..] = [];
    assert(kboot_workflow::wf_start(db, "merchant_payout", "m_risk", "{\"amount\":999999}", wf2).is_ok());
    let _ = await kboot_workflow::dispatch_workflow(db, ctx, wf2[..]);
    assert(kboot_workflow::wf_deliver_signal(db, wf2[..], "compliance.decision", "{\"approved\":false}").is_ok());
    let _ = await kboot_workflow::dispatch_workflow(db, ctx, wf2[..]);
    assert(ffi::atomic_load_i64(comp_ptr) == 1);
    var st2: u8[>..] = [];
    assert(kboot_workflow::wf_status(db, wf2[..], st2) && st2[..] == "failed");

    // 4. Parent -> Child Atomic Job Chain Handoff
    var parent_id: u8[>..] = [];
    var child_id: u8[>..] = [];
    let created, e_enq = kboot_queue::enqueue_unique(db, "payouts", "emit_receipt", "{}", "uniq_p1", 0, 3, "", parent_id);
    assert(created && e_enq.is_ok());
    assert(kboot_queue::enqueue_chain_next(db, parent_id[..], "payouts", "notify_webhook", "{}", 3, child_id).is_ok());
    assert(kboot_queue::queue_count_status(db, "payouts", "waiting_chain") == 1);

    var j_parent = ClaimedJob { .. };
    var j_pay: u8[>..] = [];
    let got_p, _ = kboot_queue::claim_next_with_lease(db, "payouts", kboot_ddd::now_ms() + 1000, 5000, j_parent, j_pay);
    assert(got_p && j_parent.id[..] == parent_id[..]);
    assert(kboot_queue::job_complete(db, j_parent).is_ok());
    assert(kboot_queue::queue_count_status(db, "payouts", "pending") == 1);

    // 5. Mesh CircuitBreaker & Fenced Idempotency-Key
    var cb = CircuitBreaker { failure_threshold: 2, reset_timeout_ms: 500, half_open_max_probes: 1, success_threshold: 1, .. };
    assert(kboot_mesh::cb_allow(cb, 1000));
    kboot_mesh::cb_record_failure(cb, 1000);
    kboot_mesh::cb_record_failure(cb, 1010);
    assert(!kboot_mesh::cb_allow(cb, 1100));
    assert(kboot_mesh::cb_allow(cb, 1600));
    kboot_mesh::cb_record_success(cb);
    assert(cb.state == kboot_mesh::CB_CLOSED);

    var epoch: i64 = 0; var cst: i32 = 0; var cbody: u8[>..] = [];
    let ist, ierr = kboot_mesh::idempotency_begin_fenced(db, "payout:req-1", "sha256_abc", 2000, 30000, epoch, cst, cbody);
    assert(ierr.is_ok() && ist == kboot_mesh::IDEM_ACQUIRED && epoch == 1);
    let comp_ok, _ = kboot_mesh::idempotency_complete_fenced(db, "payout:req-1", epoch, 202, "{\"workflow_id\":\"wf_1\"}", 2050);
    assert(comp_ok);
    let ist2, _ = kboot_mesh::idempotency_begin_fenced(db, "payout:req-1", "sha256_abc", 2100, 30000, epoch, cst, cbody);
    assert(ist2 == kboot_mesh::IDEM_REPLAY && cst == 202 && cbody[..] == "{\"workflow_id\":\"wf_1\"}");
    return true;
}

fn main() {
    assert(run_payout_tests().join());
    print("payout_saga async-first mini-project test passed!");
}
