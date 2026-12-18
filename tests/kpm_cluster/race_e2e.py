#!/usr/bin/env python3
"""Multi-process concurrency race-condition E2E harness for KBoot v0.6.0 under ./kpm.

Hammers 5 live OS processes (3 x ledger-svc + 2 x gateway-svc) managed by ./kpm
to empirically validate every formally verified concurrency guarantee under real
multi-process contention.
"""

import concurrent.futures
import hashlib
import hmac
import json
import os
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request

LEDGER_PORTS = [19100, 19101, 19102]
GATEWAY_PORTS = [19200, 19201]
WEBHOOK_SECRET = "mesh-wh-secret"

KPM_BIN = os.environ["KPM_BIN"]
KPM_ROOT = os.environ["KPM_ROOT"]
DB_PATH = os.environ["DATABASE_PATH"]


def http_req(port: int, method: str, path: str, body=None, headers=None, timeout=5.0):
    url = f"http://127.0.0.1:{port}{path}"
    data = None
    hdrs = {"Connection": "close"}
    if body is not None:
        if isinstance(body, str):
            data = body.encode("utf-8")
        else:
            data = json.dumps(body, separators=(",", ":")).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, raw
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        return e.code, raw
    except Exception as e:
        return 0, str(e)


def kpm_cmd(*args: str) -> str:
    env = os.environ.copy()
    env["KPM_ROOT"] = KPM_ROOT
    res = subprocess.run([KPM_BIN, *args], env=env, capture_output=True, text=True, check=True)
    return res.stdout.strip()


def wait_port_healthy(port: int, timeout: float = 8.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        st, _ = http_req(port, "GET", "/health", timeout=1.0)
        if st == 200:
            return
        time.sleep(0.05)
    raise RuntimeError(f"Service on port {port} did not become healthy within {timeout}s")


def wait_port_down(port: int, timeout: float = 5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        st, _ = http_req(port, "GET", "/health", timeout=0.5)
        if st == 0:
            return
        time.sleep(0.05)
    raise RuntimeError(f"Service on port {port} did not stop within {timeout}s")


def test_1_cas_optimistic_lock_storm():
    print("\n[Race 1/6] Multi-process CAS Optimistic Lock Debit Storm (60 concurrent debits across 3 ledger OS processes)...")
    st, raw = http_req(LEDGER_PORTS[0], "POST", "/v1/accounts/seed", {"id": "acc_cas", "balance_cents": 10000})
    assert st == 200, f"seed failed: {st} {raw}"

    def do_debit(i: int):
        port = LEDGER_PORTS[i % len(LEDGER_PORTS)]
        return http_req(port, "POST", "/v1/accounts/acc_cas/debit", {"amount_cents": 100})

    with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
        results = list(pool.map(do_debit, range(60)))

    ok = [r for r in results if r[0] == 200]
    conflicts = [r for r in results if r[0] == 409]
    other = [r for r in results if r[0] not in (200, 409)]
    assert not other, f"unexpected HTTP statuses during CAS storm: {other[:5]}"
    assert len(ok) > 0, "expected at least one committed debit"
    assert len(conflicts) > 0, "expected genuine CAS contention conflicts across 3 OS processes"

    st, raw = http_req(LEDGER_PORTS[1], "GET", "/v1/accounts/acc_cas")
    assert st == 200, f"get_account failed: {st} {raw}"
    acc = json.loads(raw)
    expected_bal = 10000 - len(ok) * 100
    expected_ver = 1 + len(ok)
    assert acc["balance_cents"] == expected_bal, (
        f"LOST UPDATE DETECTED! balance={acc['balance_cents']} expected={expected_bal} ok={len(ok)}"
    )
    assert acc["version"] == expected_ver, f"version mismatch: {acc['version']} != {expected_ver}"
    print(f"  PASS: ok={len(ok)}, cas_conflicts={len(conflicts)}, final_balance={acc['balance_cents']}, version={acc['version']} (0 lost updates)")
    return len(ok)


def test_2_idempotency_key_storm():
    print("\n[Race 2/6] Cross-process Idempotency-Key Storm (30 concurrent requests across 2 gateways -> 3 ledgers)...")
    st, raw = http_req(LEDGER_PORTS[0], "POST", "/v1/accounts/seed", {"id": "acc_idem", "balance_cents": 10000})
    assert st == 200, f"seed failed: {st} {raw}"

    key = "idem-storm-key-001"
    payload = {"amount_cents": 250}

    def fire(i: int):
        gw = GATEWAY_PORTS[i % len(GATEWAY_PORTS)]
        return http_req(
            gw, "POST", "/v1/proxy/debit/acc_idem", payload,
            headers={"Idempotency-Key": key, "X-Trace-Id": f"trace-idem-{i}"}
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as pool:
        results = list(pool.map(fire, range(30)))

    ok_bodies = [raw for st, raw in results if st == 200]
    in_prog = [raw for st, raw in results if st == 409]
    bad = [(st, raw) for st, raw in results if st not in (200, 409)]
    assert not bad, f"unexpected statuses in idempotency storm: {bad[:5]}"
    assert len(ok_bodies) >= 1, "expected at least 1 winning 200 response"

    # Follow-up sequential replays across both gateways must all return identical cached 200 JSON
    for i in range(5):
        gw = GATEWAY_PORTS[i % len(GATEWAY_PORTS)]
        st, raw = http_req(gw, "POST", "/v1/proxy/debit/acc_idem", payload, headers={"Idempotency-Key": key})
        assert st == 200, f"replay {i} failed: {st} {raw}"
        ok_bodies.append(raw)

    unique_bodies = set(ok_bodies)
    assert len(unique_bodies) == 1, f"replayed responses diverged: {unique_bodies}"

    # Same key + different body MUST be rejected with 422 idempotency_conflict
    st_bad, raw_bad = http_req(
        GATEWAY_PORTS[0], "POST", "/v1/proxy/debit/acc_idem",
        {"amount_cents": 999}, headers={"Idempotency-Key": key}
    )
    assert st_bad == 422, f"expected 422 payload hash conflict, got {st_bad} {raw_bad}"

    # Verify balance debited EXACTLY ONCE
    st, raw = http_req(LEDGER_PORTS[2], "GET", "/v1/accounts/acc_idem")
    acc = json.loads(raw)
    assert acc["balance_cents"] == 9750 and acc["version"] == 2, (
        f"IDEMPOTENCY VIOLATION! balance={acc['balance_cents']} version={acc['version']}"
    )
    print(f"  PASS: 35 requests (200={len(ok_bodies)}, 409_in_progress={len(in_prog)}), 1 unique cached body, 422 conflict enforced, balance=9750 (exact 1 debit)")


def test_3_distributed_lock_storm():
    print("\n[Race 3/6] Multi-process Lease-Fenced DistributedLock Storm (4 waves x 18 concurrent across 3 ledgers)...")
    acquired_total = 0
    busy_total = 0

    for wave in range(4):
        def try_lock(i: int):
            port = LEDGER_PORTS[i % len(LEDGER_PORTS)]
            return http_req(port, "POST", "/v1/locks/critical", {"lock_name": "payout-batch", "hold_ms": 15})

        with concurrent.futures.ThreadPoolExecutor(max_workers=18) as pool:
            res = list(pool.map(try_lock, range(18)))

        for st, raw in res:
            if st == 200:
                body = json.loads(raw)
                assert body["acquired"] is True and body["fenced"] is True, f"unfenced lock win: {body}"
                acquired_total += 1
            elif st == 409:
                busy_total += 1
            else:
                raise AssertionError(f"unexpected lock response: {st} {raw}")
        time.sleep(0.025)

    assert acquired_total >= 4, f"expected >=4 successful lock waves, got {acquired_total}"
    assert busy_total > 0, "expected contention rejections (409)"

    conn = sqlite3.connect(DB_PATH)
    rows = conn.execute(
        "SELECT epoch, instance_id, entered_ms, exited_ms FROM lock_spans "
        "WHERE lock_name = 'payout-batch' ORDER BY epoch ASC"
    ).fetchall()
    conn.close()

    assert len(rows) == acquired_total, f"span count mismatch: {len(rows)} != {acquired_total}"
    epochs = [r[0] for r in rows]
    assert epochs == list(range(1, len(rows) + 1)), f"non-monotonic epochs: {epochs}"
    for i in range(1, len(rows)):
        prev_epoch, prev_inst, prev_in, prev_out = rows[i - 1]
        cur_epoch, cur_inst, cur_in, cur_out = rows[i]
        assert prev_out <= cur_in, (
            f"MUTUAL EXCLUSION VIOLATION! epoch {prev_epoch} ({prev_inst} [{prev_in},{prev_out}]) "
            f"overlapped epoch {cur_epoch} ({cur_inst} [{cur_in},{cur_out}])"
        )
    winners = sorted(set(r[1] for r in rows))
    print(f"  PASS: acquired={acquired_total}, rejected_409={busy_total}, monotonic epochs 1..{len(rows)}, 0 overlaps, winners={winners}")


def test_4_job_queue_multiprocess_race():
    print("\n[Race 4/6] Multi-process Lease-Fenced Job Queue Race (80 concurrent duplicate enqueues -> 40 jobs drained by 3 OS processes)...")
    tasks = [f"job-k-{i:02d}" for i in range(40)] * 2  # each unique key sent twice concurrently

    def enqueue_one(idx_key):
        idx, key = idx_key
        port = LEDGER_PORTS[idx % len(LEDGER_PORTS)]
        return http_req(port, "POST", "/v1/jobs/enqueue", {"idempotency_key": key, "payload": f"{{\"k\":\"{key}\"}}"})

    with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
        results = list(pool.map(enqueue_one, enumerate(tasks)))

    created = 0
    deduped = 0
    for st, raw in results:
        assert st == 200, f"enqueue failed: {st} {raw}"
        b = json.loads(raw)
        if b["created"]:
            created += 1
        else:
            deduped += 1

    assert created == 40 and deduped == 40, f"idempotent enqueue mismatch: created={created}, deduped={deduped}"

    # Wait for the 3 competing ledger OS processes to drain all 40 jobs
    deadline = time.monotonic() + 10.0
    stats = None
    while time.monotonic() < deadline:
        st, raw = http_req(LEDGER_PORTS[0], "GET", "/v1/stats")
        assert st == 200
        stats = json.loads(raw)
        if stats["jobs_incomplete"] == 0 and stats["job_exec_total"] >= 40:
            break
        time.sleep(0.05)

    assert stats is not None and stats["jobs_incomplete"] == 0, f"jobs did not drain: {stats}"
    assert stats["job_exec_total"] == 40 and stats["job_exec_distinct"] == 40, (
        f"DOUBLE JOB EXECUTION DETECTED! total={stats['job_exec_total']} distinct={stats['job_exec_distinct']}"
    )

    conn = sqlite3.connect(DB_PATH)
    per_inst = conn.execute(
        "SELECT instance_id, COUNT(*) FROM ledger_audit WHERE kind='job_exec' GROUP BY instance_id ORDER BY instance_id"
    ).fetchall()
    conn.close()
    print(f"  PASS: 80 enqueues -> 40 created + 40 deduped; executed=40/40 (0 duplicates); distribution={dict(per_inst)}")


def test_5_outbox_and_webhook_inbox_storm(expected_outbox_events: int):
    print("\n[Race 5/6] Signed Outbox Relay & Webhook Inbox Dedup Storm (30 duplicate signed webhooks + 2 concurrent gateway relayers)...")
    # Part A: Tampered signature rejected with 401
    ev_id = "evt_storm_001"
    payload_str = '{"source":"storm","amount":77}'
    bad_env = f'{{"event_id":"{ev_id}","event_type":"test.storm","signature":"{"0"*64}","payload":{payload_str}}}'
    st_bad, raw_bad = http_req(LEDGER_PORTS[0], "POST", "/v1/webhooks/events", bad_env)
    assert st_bad == 401, f"tampered webhook must be 401, got {st_bad} {raw_bad}"

    # Part B: 30 concurrent valid signed duplicates across 3 ledger OS processes -> EXACTLY 1 accepted
    sig = hmac.new(WEBHOOK_SECRET.encode(), f"{ev_id}.{payload_str}".encode(), hashlib.sha256).hexdigest()
    good_env = f'{{"event_id":"{ev_id}","event_type":"test.storm","signature":"{sig}","payload":{payload_str}}}'

    def send_wh(i: int):
        port = LEDGER_PORTS[i % len(LEDGER_PORTS)]
        return http_req(port, "POST", "/v1/webhooks/events", good_env)

    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as pool:
        wh_res = list(pool.map(send_wh, range(30)))

    accepted = 0
    ignored = 0
    for st, raw in wh_res:
        assert st == 200, f"webhook delivery failed: {st} {raw}"
        if json.loads(raw)["accepted"]:
            accepted += 1
        else:
            ignored += 1
    assert accepted == 1 and ignored == 29, f"INBOX DEDUP VIOLATION! accepted={accepted} ignored={ignored}"

    # Part C: 2 gateways race to relay all pending DDD Outbox events simultaneously
    def relay_call(gw_port: int):
        return http_req(gw_port, "POST", "/v1/relay/tick", "{}")

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        relay_res = list(pool.map(relay_call, [GATEWAY_PORTS[0], GATEWAY_PORTS[1], GATEWAY_PORTS[0], GATEWAY_PORTS[1]]))

    for st, raw in relay_res:
        assert st == 200, f"relay tick failed: {st} {raw}"

    st, raw = http_req(LEDGER_PORTS[0], "GET", "/v1/stats")
    stats = json.loads(raw)
    assert stats["outbox_pending"] == 0, f"outbox still has pending rows: {stats}"
    assert stats["outbox_published"] == expected_outbox_events, (
        f"outbox published mismatch: {stats['outbox_published']} != {expected_outbox_events}"
    )
    expected_inbox = expected_outbox_events + 1
    assert stats["inbox_applied_total"] == expected_inbox and stats["inbox_applied_distinct"] == expected_inbox, (
        f"OUTBOX/INBOX EXACT-ONCE VIOLATION! stats={stats} expected_inbox={expected_inbox}"
    )
    print(
        f"  PASS: 401 tamper check ok; 30x duplicate webhook -> 1 accepted + 29 deduped; "
        f"outbox_published={stats['outbox_published']}, inbox_applied={stats['inbox_applied_total']}/{stats['inbox_applied_distinct']}"
    )


def test_6_kpm_failover_and_circuit_breaker():
    print("\n[Race 6/6] Live ./kpm Process Kill Failover & CircuitBreaker (Closed -> Open -> HalfOpen -> Closed)...")
    st, raw = http_req(LEDGER_PORTS[1], "POST", "/v1/accounts/seed", {"id": "acc_failover", "balance_cents": 5000})
    assert st == 200, f"seed failed: {st} {raw}"

    # Kill ledger-0 via ./kpm while traffic flows through gateways
    kpm_cmd("stop", "ledger-0")
    wait_port_down(LEDGER_PORTS[0])

    seen_instances = set()
    for i in range(10):
        gw = GATEWAY_PORTS[i % len(GATEWAY_PORTS)]
        st, raw = http_req(gw, "POST", "/v1/proxy/debit/acc_failover", {"amount_cents": 100})
        assert st == 200, f"failover request {i} failed after stopping ledger-0: {st} {raw}"
        seen_instances.add(json.loads(raw)["instance"])

    assert "ledger-0" not in seen_instances and len(seen_instances) >= 1, f"unexpected failover instances: {seen_instances}"
    st, raw = http_req(LEDGER_PORTS[1], "GET", "/v1/accounts/acc_failover")
    assert json.loads(raw)["balance_cents"] == 4000, f"failover accounting wrong: {raw}"
    print(f"  Step 6a PASS: killed ledger-0 via kpm -> 10/10 RPCs succeeded via Mesh failover to {sorted(seen_instances)}")

    # Kill remaining ledger workers (ledger-1, ledger-2) while gateways stay UP
    kpm_cmd("stop", "ledger-1")
    kpm_cmd("stop", "ledger-2")
    wait_port_down(LEDGER_PORTS[1])
    wait_port_down(LEDGER_PORTS[2])

    # Trigger failure_threshold=3 on gateway-0 -> CircuitBreaker opens!
    for attempt in range(3):
        st, raw = http_req(GATEWAY_PORTS[0], "POST", "/v1/proxy/debit/acc_failover", {"amount_cents": 100})
        assert st == 503, f"expected 503 during total outage attempt {attempt}, got {st} {raw}"

    # 4th call must immediately short-circuit with circuit_open (cb_state == 1)
    st, raw = http_req(GATEWAY_PORTS[0], "POST", "/v1/proxy/debit/acc_failover", {"amount_cents": 100})
    body = json.loads(raw)
    assert st == 503 and body["error"] == "circuit_open" and body["cb_state"] == 1, (
        f"CircuitBreaker did not short-circuit open: {st} {body}"
    )
    print("  Step 6b PASS: all 3 ledgers stopped -> gateway-0 CircuitBreaker tripped OPEN (503 circuit_open)")

    # Restart all 3 ledger OS processes via ./kpm, wait for health + CircuitBreaker reset_timeout_ms (1200ms)
    kpm_cmd("start", "ledger-0")
    kpm_cmd("start", "ledger-1")
    kpm_cmd("start", "ledger-2")
    for p in LEDGER_PORTS:
        wait_port_healthy(p)

    time.sleep(1.35)

    # Probe request transitions Open -> HalfOpen -> Closed
    st, raw = http_req(GATEWAY_PORTS[0], "POST", "/v1/proxy/debit/acc_failover", {"amount_cents": 100})
    assert st == 200, f"HalfOpen recovery probe failed: {st} {raw}"

    st_m, raw_m = http_req(GATEWAY_PORTS[0], "GET", "/v1/mesh/state")
    mstate = json.loads(raw_m)
    assert mstate["cb_state"] == 0 and mstate["healthy_ledgers"] == 3, (
        f"CircuitBreaker did not close cleanly: {mstate}"
    )
    st_a, raw_a = http_req(LEDGER_PORTS[0], "GET", "/v1/accounts/acc_failover")
    assert json.loads(raw_a)["balance_cents"] == 3900, f"post-recovery balance wrong: {raw_a}"
    print("  Step 6c PASS: ledgers restarted via kpm -> CircuitBreaker recovered HalfOpen -> Closed (healthy_ledgers=3, balance=3900)")

    # Step 6d (Pass-5): Ungraceful SIGKILL crash failover (bypasses defer service_deregister, leaving stale 'up' row!)
    pid_out = subprocess.check_output(["lsof", "-tiTCP:19102", "-sTCP:LISTEN"], text=True).strip().splitlines()
    assert pid_out, "could not locate live PID for ledger-2 on :19102"
    os.kill(int(pid_out[0]), 9)  # SIGKILL -> no graceful deregistration!
    time.sleep(0.05)  # allow OS kernel to tear down killed process FD table -> deterministic ECONNREFUSED (-2)
    seen_after_kill = set()
    for i in range(6):
        st, raw = http_req(
            GATEWAY_PORTS[0],
            "POST",
            "/v1/proxy/debit/acc_failover",
            {"amount_cents": 100},
            headers={"Idempotency-Key": f"sigkill-failover-{i}"},
        )
        assert st == 200, f"SIGKILL failover request {i} failed: {st} {raw}"
        seen_after_kill.add(json.loads(raw)["instance"])
    st_b, raw_b = http_req(LEDGER_PORTS[0], "GET", "/v1/accounts/acc_failover")
    assert json.loads(raw_b)["balance_cents"] == 3300, f"post-SIGKILL balance wrong: {raw_b}"
    wait_port_healthy(LEDGER_PORTS[2])
    print(f"  Step 6d PASS: SIGKILL on ledger-2 (stale 'up' row) -> 6/6 RPCs succeeded via dead-socket failover to {sorted(seen_after_kill)} & kpm auto-restarted ledger-2 (balance=3300)")


def main():
    print("=== KBoot v0.6.0 Multi-Process Concurrency Race E2E Suite (./kpm 5-Process Cluster) ===")
    for p in LEDGER_PORTS + GATEWAY_PORTS:
        wait_port_healthy(p)
    print(f"All 5 OS processes healthy: ledgers={LEDGER_PORTS}, gateways={GATEWAY_PORTS}")

    ok_s1 = test_1_cas_optimistic_lock_storm()
    test_2_idempotency_key_storm()
    test_3_distributed_lock_storm()
    test_4_job_queue_multiprocess_race()
    test_5_outbox_and_webhook_inbox_storm(expected_outbox_events=ok_s1 + 1)
    test_6_kpm_failover_and_circuit_breaker()

    print("\nALL 6 MULTI-PROCESS CONCURRENCY RACE TESTS PASSED!")


if __name__ == "__main__":
    main()
