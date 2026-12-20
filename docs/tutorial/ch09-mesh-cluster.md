# Chapter 9: Service Mesh, CircuitBreaker, Idempotency Fencing & 5-Process `kboot dev`

> **Goals**: Scale from a single binary to a fault-tolerant multi-process cluster using `kboot-mesh` and `kboot-cli` — DB-backed service discovery & Round-Robin failover, epoch-fenced `CircuitBreaker` (`CircuitBreaker.tla`), lease-fenced `Idempotency-Key` & event inbox (`IdempotencyInbox.tla`), HMAC-signed webhooks, and `kboot.dev.kcl` hot-reloading orchestration.

## 9.1 Discovery, Round-Robin & Epoch-Fenced `CircuitBreaker`

```k
let now = kboot_ddd::now_ms();
assert(kboot_mesh::service_register(db, "ledger", "ledger-1", "127.0.0.1", 19100, 10000, now).is_ok());

var ledger_cb = CircuitBreaker { failure_threshold: 3, open_cooldown_ms: 5000, .. };
var rr_cursor: i64 = 0;
var status: i32 = 0;
var ack = LedgerAck { .. };

let rpc_err = kboot_mesh::rpc_post_json(
    db, "ledger", "/ledger/post", req_dto, ack,
    req.trace_id[..], idem_key, bearer, ledger_cb, rr_cursor, 3000, status
);
```

`CircuitBreaker` issues `(admitted_state, admitted_epoch)` tokens so late failures from an older `Closed` epoch never trip a recovering `HalfOpen` probe (`CircuitBreaker.tla`).

## 9.2 Lease-Fenced `Idempotency-Key` & Webhook Inbox (`IdempotencyInbox.tla`)

```k
var lease_epoch: i64 = 0;
var cached_status: i32 = 0;
var cached_body: u8[>..] = [];
let decision, ierr = kboot_mesh::idempotency_begin_fenced(
    db, scope_key, req_hash, kboot_ddd::now_ms(), 15000, lease_epoch, cached_status, cached_body
);
if !ierr.is_ok() { let _ = resp.error(ierr); return; } // Payload mismatch -> 409 Conflict
if decision == kboot_mesh::IDEM_REPLAY { let _ = resp.json(cached_status, cached_body[..]); return; }
if decision == kboot_mesh::IDEM_IN_PROGRESS {
    let _ = resp.error(kboot_ddd::err_conflict("idempotency_in_progress", "request in progress"));
    return;
}
// decision == kboot_mesh::IDEM_ACQUIRED -> commit response with lease_epoch fence
let _, _ = kboot_mesh::idempotency_complete_fenced(db, scope_key, lease_epoch, 201, body[..], kboot_ddd::now_ms());
```

Downstream webhook receivers verify `kboot_mesh::webhook_verify(event_id, body, sig_hex, secret)` and deduplicate with `kboot_mesh::mesh_inbox_accept`.

## 9.3 Declarative 5-Process Cluster with `kboot.dev.kcl`

```kcl
service "ledger" {
    entry = "ledger_svc.k"
    port = 19100
    workers = 3
    prefix = "/ledger"
    env = { DB_PATH = "/tmp/kpm_mesh.db" }
}

service "gateway" {
    entry = "gateway_svc.k"
    port = 19200
    workers = 2
    prefix = "/v1"
    env = { DB_PATH = "/tmp/kpm_mesh.db", UPSTREAM = "ledger", IDEM_TTL_MS = "15000" }
}
```

```bash
./build/kboot dev --dir tests/kpm_cluster --proxy 19300 --proxy-service gateway --logs
make pure-k-check && make test && make test-examples && make test-kpm-race && make verify
```

- Previous: [Chapter 8 · Memoized Workflows](ch08-workflows-saga.html)
- Syllabus: [KBoot Complete Textbook](../tutorial.html)
- Reference: [kboot-mesh](../packages/kboot-mesh.html) · [CircuitBreaker](../packages/kboot-mesh-breaker.html) · [Idempotency & Inbox](../packages/kboot-mesh-idempotency.html) · [kboot-cli Dev Cluster](../packages/kboot-cli-dev.html)
