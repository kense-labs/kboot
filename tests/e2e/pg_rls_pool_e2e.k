// Live PostgreSQL 16 Row-Level Security + DbPool End-to-End Verification.
// Proves that a 1-connection KBoot DbPool sharing a single PostgreSQL TCP session
// strictly isolates same-named projects across organizations (`orgA/app` vs `orgB/app`)
// using `db_pool_with_tenant` (`set_config('app.org_id', ..., true)` + `RESET`/`DISCARD ALL`).
import std;
import os;
import kboot_ddd;
import kboot_orm;

fn query_visible_count(db: const kboot_orm::Db&) -> i64 {
    let st, err = kboot_orm::db_prepare(db, "SELECT count(*) FROM kense_rls_docs");
    assert(err.is_ok());
    defer kboot_orm::sqlite_finalize(st);
    assert(kboot_orm::sqlite_step(st) == kboot_orm::SQLITE_ROW);
    return kboot_orm::sqlite_col_int(st, 0);
}

fn main() {
    var pg_url: u8[>..] = [];
    assert(env("KBOOT_PG_RLS_URL", pg_url) && pg_url.len > 0);

    // Pool of size 1: forces BOTH tenants to reuse the EXACT SAME PostgreSQL TCP connection!
    var pool, ep = kboot_orm::db_pool_open(kboot_orm::DbPoolConfig {
        url: kboot_ddd::clip(pg_url[..], 255),
        max_conns: 1,
        acquire_timeout_ms: 5000,
        reset_on_release: true,
    });
    assert(ep.is_ok());

    let sc_a = kboot_ddd::project_scope_new("orgA", "app", "alice", 1, "req_a");
    let sc_b = kboot_ddd::project_scope_new("orgB", "app", "bob", 1, "req_b");

    // 1. Org A inserts 2 private docs inside `orgA/app`
    let ea = kboot_orm::db_pool_with_tenant(pool, sc_a) { db =>
        kboot_orm::db_exec(db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'secret-a1'), ('orgA', 'app', 'secret-a2')")
    };
    assert(ea.is_ok());

    // 2. Org B reuses the EXACT SAME pooled PG connection: must see 0 rows from Org A, then insert 1 row of its own
    var seen_b_before: i64 = -1;
    var seen_b_after: i64 = -1;
    let eb = kboot_orm::db_pool_with_tenant(pool, sc_b) { db =>
        seen_b_before = query_visible_count(db);
        let ie = kboot_orm::db_exec(db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgB', 'app', 'secret-b1')");
        seen_b_after = query_visible_count(db);
        ie
    };
    assert(eb.is_ok() && seen_b_before == 0 && seen_b_after == 1);

    // 3. Org A reuses the same connection again: must see ONLY its 2 rows (never Org B's row!)
    var seen_a: i64 = -1;
    let ea2 = kboot_orm::db_pool_with_tenant(pool, sc_a) { db =>
        seen_a = query_visible_count(db);
        kboot_ddd::ok_err()
    };
    assert(ea2.is_ok() && seen_a == 2);

    // 4. Unbound raw checkout after release MUST see 0 rows because DISCARD ALL / RESET scrubbed session GUCs!
    var raw_c = kboot_orm::PooledConn { .. };
    assert(kboot_orm::db_pool_acquire(pool, raw_c).is_ok());
    assert(query_visible_count(raw_c.db) == 0);
    assert(kboot_orm::db_pool_release(pool, raw_c));

    // 5. Cross-tenant INSERT attempt by Org A into Org B must be REJECTED by PostgreSQL RLS WITH CHECK!
    let e_cross = kboot_orm::db_pool_with_tenant(pool, sc_a) { db =>
        kboot_orm::db_exec(db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgB', 'app', 'forged')")
    };
    assert(e_cross.is_err());

    // 6. Live PostgreSQL 16 Nested Savepoint Propagation (`db_tx_nested`) + `db_test_rollback_scope`!
    var pg_sp_conn = kboot_orm::PooledConn { .. };
    assert(kboot_orm::db_pool_acquire(pool, pg_sp_conn).is_ok());
    var tx = kboot_orm::tx_scope_new(pg_sp_conn.db);
    let esp = kboot_orm::db_tx_nested(tx) { t1 =>
        let eb_sp = kboot_orm::db_exec(t1.db, "SELECT set_config('app.org_id','orgA',true), set_config('app.project_id','app',true)");
        assert(eb_sp.is_ok());
        let _ = kboot_orm::db_exec(t1.db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'sp-outer')");
        let e_in_rb = kboot_orm::db_tx_nested(t1) { t2 =>
            let _ = kboot_orm::db_exec(t2.db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'sp-rolled-back')");
            kboot_ddd::err_validation("sp", "rollback inner savepoint only")
        };
        assert(e_in_rb.is_err());
        kboot_orm::db_tx_nested(t1) { t2 =>
            kboot_orm::db_exec(t2.db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'sp-inner-ok')")
        }
    };
    assert(esp.is_ok() && tx.depth == 0);
    // Auto-rollback test fixture leaves row count unchanged on live PostgreSQL 16!
    let erbf = kboot_orm::db_test_rollback_scope(pg_sp_conn.db) { tdb =>
        let _ = kboot_orm::db_exec(tdb, "SELECT set_config('app.org_id','orgA',true), set_config('app.project_id','app',true)");
        kboot_orm::db_exec(tdb, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'ephemeral-pg')")
    };
    assert(erbf.is_ok());
    assert(kboot_orm::db_pool_release(pool, pg_sp_conn));

    // Org A now has exactly 2 (initial) + 2 (sp-outer + sp-inner-ok) = 4 rows (sp-rolled-back & ephemeral-pg absent!)
    var seen_a_final: i64 = -1;
    let ea3 = kboot_orm::db_pool_with_tenant(pool, sc_a) { db =>
        seen_a_final = query_visible_count(db);
        kboot_ddd::ok_err()
    };
    assert(ea3.is_ok() && seen_a_final == 4);

    var st = kboot_orm::DbPoolStats { .. };
    assert(kboot_orm::db_pool_stats(pool, st));
    assert(st.total_checkouts == 7 && st.total_resets == 7 && st.evicted_dirty_conns == 0 && st.idle_conns == 1);

    // 7. Live PostgreSQL 16 Migration Lease Lock + Expand/Verify/Rollback + Two-Phase Quota Ledger!
    var pg_gov = kboot_orm::PooledConn { .. };
    assert(kboot_orm::db_pool_acquire(pool, pg_gov).is_ok());
    assert(kboot_orm::init_upgrade_tables(pg_gov.db).is_ok());
    assert(kboot_orm::init_quota_tables(pg_gov.db).is_ok());
    var pg_ep1: i64 = 0; var pg_ep2: i64 = 0;
    let pg_a1, _ = kboot_orm::migration_lock_acquire(pg_gov.db, "pg-node-1", 1000, 5000, pg_ep1);
    assert(pg_a1 && pg_ep1 == 1);
    let pg_a2, _ = kboot_orm::migration_lock_acquire(pg_gov.db, "pg-node-2", 2000, 5000, pg_ep2);
    assert(!pg_a2);
    let pg_r1, _ = kboot_orm::migration_lock_release(pg_gov.db, "pg-node-1", pg_ep1);
    assert(pg_r1);
    assert(kboot_orm::upgrade_begin_expand(pg_gov.db, "kstack", 1, 2, 1000).is_ok());
    assert(kboot_orm::upgrade_check_reader_compat(pg_gov.db, "kstack", 1));
    let pg_vr, _ = kboot_orm::upgrade_verify_ready(pg_gov.db, "kstack", 1100); assert(pg_vr);
    let pg_rb, _ = kboot_orm::upgrade_rollback_safe(pg_gov.db, "kstack", 1200); assert(pg_rb);
    assert(!kboot_orm::upgrade_check_reader_compat(pg_gov.db, "kstack", 2));

    assert(kboot_orm::quota_set_limit(pg_gov.db, "pg:orgA", "2026-12", 10, 1000).is_ok());
    let pq1, epq1 = kboot_orm::quota_reserve(pg_gov.db, "pg:orgA", "pg_res_1", 7, 1000, 5000);
    assert(epq1.is_ok() && pq1 == kboot_orm::QUOTA_OK);
    let pq_ov, epq_ov = kboot_orm::quota_reserve(pg_gov.db, "pg:orgA", "pg_res_2", 4, 1000, 5000);
    assert(epq_ov.is_err() && pq_ov == kboot_orm::QUOTA_INSUFFICIENT);
    let pqs, epqs = kboot_orm::quota_settle(pg_gov.db, "pg_res_1", 5, 1200);
    assert(epqs.is_ok() && pqs == kboot_orm::QUOTA_OK);
    var ql: i64 = 0; var qu: i64 = 0; var qr: i64 = 0; var qa: i64 = 0;
    assert(kboot_orm::quota_balance(pg_gov.db, "pg:orgA", ql, qu, qr, qa) && ql == 10 && qu == 5 && qr == 0 && qa == 5);
    assert(kboot_orm::db_pool_release(pool, pg_gov));

    // 8. Live PostgreSQL 16 Idiomatic `using` Guards (`PoolLease`, `TxGuard`, `MigrationLockGuard`, `db_pool_with_tenant_using`)
    {
        // Uncommitted `using var tx` auto-rolls back on LIVE PG16 AND `using var lease` auto-resets via DISCARD ALL!
        {
            using var ulease = kboot_orm::pool_lease_acquire(pool);
            assert(ulease.active);
            using var utx = kboot_orm::tx_guard_begin(ulease.conn.db);
            assert(utx.active);
            assert(kboot_orm::db_pool_bind_tenant(ulease.conn, sc_a).is_ok());
            assert(kboot_orm::db_exec(utx.db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'using-auto-rb')").is_ok());
        }
        // `db_pool_with_tenant_using` commits 1 new row on Ok, rolls back on Err, and leaves active_conns == 0
        let eu_ok = kboot_orm::db_pool_with_tenant_using(pool, sc_a) { db =>
            kboot_orm::db_exec(db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'using-committed')")
        };
        assert(eu_ok.is_ok());
        let eu_err = kboot_orm::db_pool_with_tenant_using(pool, sc_a) { db =>
            let _ = kboot_orm::db_exec(db, "INSERT INTO kense_rls_docs (org_id, project_id, title) VALUES ('orgA', 'app', 'using-err-rb')");
            kboot_ddd::err_validation("abort", "rollback")
        };
        assert(eu_err.is_err());

        // Verify Org A now has exactly 4 + 1 = 5 rows (neither rolled-back row exists!)
        var seen_u: i64 = -1;
        assert(kboot_orm::db_pool_with_tenant_using(pool, sc_a) { db =>
            seen_u = query_visible_count(db);
            kboot_ddd::ok_err()
        }.is_ok());
        assert(seen_u == 5);

        // Unbound `using var lease` sees 0 rows (PG16 DISCARD ALL scrubbed GUC!) and `using var lk` auto-releases PG16 migration lock!
        {
            using var lk_lease = kboot_orm::pool_lease_acquire(pool);
            assert(lk_lease.active && query_visible_count(lk_lease.conn.db) == 0);
            {
                using var pg_lk = kboot_orm::migration_lock_guard_acquire(lk_lease.conn.db, "pg-using-1", 5000, 30000);
                assert(pg_lk.active && pg_lk.lease_epoch == 2);
                var tmp_ep: i64 = 0;
                let w2, _ = kboot_orm::migration_lock_acquire(lk_lease.conn.db, "pg-using-2", 6000, 30000, tmp_ep);
                assert(!w2);
            }
            using var pg_lk2 = kboot_orm::migration_lock_guard_acquire(lk_lease.conn.db, "pg-using-2", 7000, 30000);
            assert(pg_lk2.active && pg_lk2.lease_epoch == 3);
        }
        var st_u = kboot_orm::DbPoolStats { .. };
        assert(kboot_orm::db_pool_stats(pool, st_u) && st_u.active_conns == 0 && st_u.evicted_dirty_conns == 0);
    }

    // 9. Live Async PostgreSQL 16 SCRAM-SHA-256 (`using var pg = await pg_connect_scram_only_async(...)`)
    let at_pos = find(pg_url[..], "@127.0.0.1:");
    assert(at_pos > 0);
    let port_start = at_pos + 11;
    let slash_pos = find(pg_url[port_start..], "/");
    assert(slash_pos > 0);
    let pg_port_i64, port_ok = parse_int(pg_url[port_start..port_start + slash_pos], 10);
    assert(port_ok && pg_port_i64 > 0);
    assert(run_pg16_async_wire_e2e(pg_port_i64 as! i32).join());

    kboot_orm::db_pool_close(pool);
    print("KBOOT_PG16_RLS_POOL_E2E_OK");
}

async fn run_pg16_async_wire_e2e(pg_port: i32) -> bool {
    using var pg = await kboot_orm::pg_connect_scram_only_async("127.0.0.1", pg_port, "kboot_app", "kboot_app_pw", "postgres", 5000);
    assert(kboot_orm::pg_async_valid(pg));
    var rows: u8[>..] = [];
    let cnt = await kboot_orm::pg_exec_simple_async(pg, "SELECT 42 AS answer, current_user AS who", rows, 5000);
    assert(cnt == 1 && find(rows[..], "\"answer\":\"42\"") >= 0 && find(rows[..], "\"who\":\"kboot_app\"") >= 0);
    return true;
}
