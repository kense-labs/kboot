# Chapter 14 · Pure-K PostgreSQL v3 Wire Protocol, Single-RTT Extended Query & RLS

Calling `libpq` (`PQexec`) from an async event loop stalls the entire OS worker thread for the full LAN round-trip and disk I/O duration of PostgreSQL, while adding a heavy C/OpenSSL shared-library dependency. `kboot-orm` speaks the PostgreSQL v3.0 wire protocol directly over K's non-blocking async sockets—collapsing five Extended Query messages into **1 `write()` syscall and 1 LAN RTT**, enforcing fail-closed TLS 1.3, and evicting dirty cancelled transactions before they can poison the pool.

---

## 14.1 Fail-Closed `SSLRequest` -> TLS 1.3 -> SCRAM-SHA-256 Handshake (`PgTlsHandshake.tla`)

```
Pure-K Async Client                                 PostgreSQL 16 Backend
  │                                                           │
  ├── [00 00 00 08][04 D2 16 2F]  SSLRequest (8 bytes) ──────►│  (protocol code 1234.5679)
  │◄─ 'S' (0x53) accepted / 'N' (0x4E) refused ───────────────┤  'N' under PG_SSL_REQUIRE -> close()!
  │                                                           │
  │═════════════ Pure-K RFC 8446 TLS 1.3 Handshake ═══════════│  NoCleartextOnRequire (PgTlsHandshake.tla)
  │                                                           │
  ├── StartupMessage (0x00030000, user, database) ───────────►│
  │◄─ AuthenticationSASL ("SCRAM-SHA-256\0\0") ───────────────┤
  ├── SASLInitialResponse ('p', client-first-bare) ──────────►│
  │◄─ AuthenticationSASLContinue (r=nonce, s=salt, i=iter) ───┤
  ├── SASLResponse ('p', client-proof via PBKDF2-SHA256) ────►│
  │◄─ AuthenticationSASLFinal (v=ServerSignature) ────────────┤  Verified with checkfree fn ct_eq!
  │◄─ ReadyForQuery ('Z', len=5, 'I' idle) ───────────────────┤
```

`kboot_orm::pg_connect_tls_async` (`packages/kboot-orm/kboot_orm.k:6773`) supports `PG_SSL_DISABLE` (`0`), `PG_SSL_PREFER` (`1`), and `PG_SSL_REQUIRE` (`2`). Under `PG_SSL_REQUIRE`, if an active MITM replies `'N'` or TLS 1.3 certificate validation fails, the socket closes immediately before a single byte of `StartupMessage` or SCRAM credentials hits the NIC.

---

## 14.2 Collapsing 5 RTTs into 1 Syscall (`pg_build_extended_packed`)

On a datacenter LAN (`200 µs` RTT), sending `Parse`, `Bind`, `Describe`, `Execute`, and `Sync` sequentially wastes **1.0 ms** of network idle time and **5 user<->kernel `write()` syscalls**. `kboot_orm::pg_build_extended_packed` (`kboot_orm.k:6965-7013`) serializes all five messages into one contiguous user-space buffer flushed in **1 syscall and 1 RTT**:

```
┌──────────────────────────────────────────────────────────────────────────────┐
│ 'P' | be32(len) | 0x00 (stmt) | sql_utf8 | 0x00 | be16(0 param OIDs)         │ Parse
├──────────────────────────────────────────────────────────────────────────────┤
│ 'B' | be32(len) | 0x00 | 0x00 | be16(0) | be16(nparams)                      │ Bind
│     | [be32(len_1) | bytes_1] ... [be32(len_n) | bytes_n] | be16(0)          │
├──────────────────────────────────────────────────────────────────────────────┤
│ 'D' | be32(6)   | 'P' (portal) | 0x00                                        │ Describe
├──────────────────────────────────────────────────────────────────────────────┤
│ 'E' | be32(9)   | 0x00 (portal) | be32(0 = unlimited rows)                   │ Execute
├──────────────────────────────────────────────────────────────────────────────┤
│ 'S' | be32(4)                                                                │ Sync
└──────────────────────────────────────────────────────────────────────────────┘
```

Wire-level safety caps enforced before/during transfer:
- Rejects embedded NUL bytes (`pg_has_nul(sql)`).
- Validates every `[be32(plen) | bytes]` span in `packed_params` and caps `nparams <= 32767` (PostgreSQL `i16` protocol ceiling).
- `kboot_orm::pg_exec_params_async` (`kboot_orm.k:7015`) enforces a **16 MiB (`16,777,216` B)** response buffer ceiling during incremental `net::read_async` scanning so runaway queries cannot OOM the process.

```k
var params: u8[>..] = [];
kboot_orm::pg_params_push(params, order_id[..]);
kboot_orm::pg_params_push(params, "paid");

var rows_json: u8[>..] = [];
let nrows = await kboot_orm::pg_exec_params_async(
    conn,
    "UPDATE orders SET status = $2 WHERE id = $1 RETURNING id, status",
    params[..],
    rows_json
);
```

---

## 14.3 `PgAsyncPool` 1,088B Slab & Cancel-Safe `PgAsyncTxGuard` (`PgAsyncTxGuard.tla`)

`kboot_orm::PgAsyncPool` (`kboot_orm.k:6402`, 1,088-byte slab = 17 cache lines) stamps every checked-out slot with a monotonic `lease_gen` to reject late double-releases (`PgAsyncPool.tla`).

When an async handler holding a PostgreSQL transaction is cancelled mid-`await`, synchronous `dispose(tx)` (`kboot_orm.k:7126-7142`) guarantees no uncommitted connection ever returns to the idle pool:

```k
fn dispose(tx: PgAsyncTxGuard&) {
    if tx.active && !tx.committed && !tx.rolled_back && tx.sock > 0 {
        tx.active = false;
        tx.rolled_back = true;
        var out: u8[>..] = [];
        if pg_exec_simple(tx.sock, "ROLLBACK", out) < 0 {
            tx.dirty_socket = true;       // Rollback failed -> poison flag!
        }
    }
}

fn pg_async_lease_apply_tx(lease: PgAsyncLease&, tx: const PgAsyncTxGuard&) {
    if tx.dirty_socket || tx.active {
        lease.broken = true;              // Tells PgAsyncPool to close & evict socket!
    }
}
```

If `pg_exec_simple(tx.sock, "ROLLBACK", out)` succeeds cleanly, the socket stays reusable; if it fails (stalled/broken peer), `tx.dirty_socket` triggers `lease.broken = true` and `pg_async_lease_release` closes the TCP socket so PostgreSQL rolls back on `FIN` (`CleanConnectionOnRelease`, `EvictOnDirtyRollback`).

---

## 14.4 Kernel-Enforced Multi-Tenant `FORCE ROW LEVEL SECURITY` (`TenantPoolIsolation.tla`)

- `kboot_orm::db_pool_bind_tenant(conn, scope)` (`kboot_orm.k:4576`) validates `ProjectScope` and sets transaction-local GUCs (`SELECT set_config('app.org_id', ?, true), set_config('app.project_id', ?, true), set_config('app.actor_id', ?, true)`).
- Tables enforce `ENABLE ROW LEVEL SECURITY` + `FORCE ROW LEVEL SECURITY` so even an accidental query missing `WHERE org_id = $1` returns 0 foreign rows.
- Before returning a connection to idle, `kboot_orm::db_pool_reset_session` (`kboot_orm.k:4603`) rolls back open transactions and scrubs `app.*` GUCs (or runs `DISCARD ALL`); any failure evicts the connection unconditionally (`NoCrossTenantLeak`).

---

Next: **[Chapter 15 · Lease-Fenced Locks, Two-Phase Quotas & Epoch-Invalidated L1+L2 Cache →](ch15-locks-quotas-and-layered-cache.md)**
