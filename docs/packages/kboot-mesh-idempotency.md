# `kboot-mesh`: Lease-Fenced `Idempotency-Key`, Inbox Deduplication & Webhook Relay

> **Source**: `packages/kboot-mesh/kboot_mesh.k` (L410–L649, L756–L814)  
> **Formal Proof**: `specs/tla/IdempotencyInbox.tla` (`SingleExecutionPerKey`, `StaleLeaseFenced`, `ExactlyOnceInboxAccept`)

## 1. Idempotency Decisions & Fenced API Reference

Decision constants: `IDEM_IN_PROGRESS (0)` (concurrent replica holds lease -> 409), `IDEM_ACQUIRED (1)` (caller owns execution with `lease_epoch`), `IDEM_REPLAY (2)` (replay cached `(status, body)`). Payload hash mismatches return `409 Conflict` directly in `DomainError`.

| API | Signature | Guarantee |
| :--- | :--- | :--- |
| `idempotency_begin_fenced` | `idempotency_begin_fenced(db, key, hash, now, ttl, epoch&, st&, body&) -> i32, DomainError` | Atomic ownership or expired-lease takeover with monotonic `lease_epoch` |
| `idempotency_complete_fenced` | `idempotency_complete_fenced(db, key, epoch, st, body, now) -> bool, DomainError` | Commits response only if `lease_epoch` still matches |
| `idempotency_abort_fenced` | `idempotency_abort_fenced(db, key, epoch) -> bool` | Releases key cleanly on execution error |
| `mesh_inbox_accept` | `mesh_inbox_accept(db, event_id, type, src, payload, now) -> bool, DomainError` | Exactly-once consumer deduplication via `_kboot_inbox` |
| `webhook_sign` / `webhook_verify` | `webhook_verify(event_id, payload, sig_hex, secret) -> bool` | Constant-time HMAC-SHA256 webhook verification |
| `mesh_relay_outbox_once` | `mesh_relay_outbox_once(db, target_svc, path, secret, cb&, rr&, now, lease, max_att) -> i32, DomainError` | End-to-end signed Outbox -> Webhook delivery with circuit breaking |

- Previous: [CircuitBreaker & Fencing](kboot-mesh-breaker.html) · Live test: [tests/kpm_cluster/gateway_svc.k](../../tests/kpm_cluster/gateway_svc.k.html)
