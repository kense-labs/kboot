# 04 · Formal Engineering in KBoot: 38 `checkfree` Kernels & TLA+ Dual-Track

Production backend frameworks face two distinct classes of bugs: **single-node code defects** (out-of-bounds reads, integer overflow, division by zero, null dereferences, malformed parsers, broken state transitions) and **distributed concurrency defects** (cross-process lost updates, zombie lease holders, async cancellation leaks, double commits, lost workflow signals). KBoot combines **K's native mathematical formal verification** with **TLA+ distributed protocol model checking** into a three-layer assurance architecture.

---

## 1. KBoot's Three-Layer Formal Assurance Stack

| Layer | Engine & Primitives | What It Proves | KBoot Coverage |
|---|---|---|---|
| **Layer 1 · Code-Level Math Proofs** | Native K `checkfree fn` / `abortfree` / `nowrap` / `requires` / `ensures` / `struct invariant` / `k verify` / `k claims` | Holds across **all mathematical inputs** (never sampled): zero bounds traps, zero overflows, zero div-by-zero, zero null derefs, domain invariants, zero FFI escapes | **38 compiler-proven `checkfree fn` security & protocol kernels** across all 12 submodules; domain policies layer `nowrap` + `requires`/`ensures` |
| **Layer 2 · Distributed Protocol Proofs** | **TLA+ / TLC 2.19** (source-line anchors + `.frozen` digests + planted mutant kills) | Exhaustively explores **cross-process interleavings, crashes, timeouts, lease fencing, and mid-`await` cancellation** | **34 TLA+ specs** (base + large state spaces, 100% action coverage; see [TLA+ Verification Matrix](../verification.md)) |
| **Layer 3 · Live Infrastructure Storms** | `make test-kpm-race` + `make test-soak` + live PG16 / Redis 8 / KMQ / KFS E2E | Exercises real OS sockets, SQLite WAL, PostgreSQL `FORCE RLS`, and multi-process locks under load | 5-process `kpm` cluster (**6 live race storms**) + Keep-Alive/SSE/Gzip soak |

**Why both formal tracks are essential:**
- TLA+ alone cannot catch an array out-of-bounds index in a UTF-8 validator or an `i64` overflow in `amount * bps` inside a single step;
- Single-function contract proofs alone cannot catch two OS processes reading the same `version` concurrently or a mid-`await` cancellation leaking a pool slot.
- Native K proofs verify **each atomic action's mathematical implementation**, while TLA+ verifies **how atomic actions interleave across processes and crashes**—linked directly via `anchors.sh`.

---

## 2. Inventory of KBoot's 38 Compiler-Proven `checkfree fn` Kernels (All 12 Subpackages)

Every high-risk parser, constant-time comparator, SQL/Header/URL injection guard, state-machine transition, and histogram hot path across all 12 KBoot submodules is enforced as `checkfree fn` (the build fails if even one runtime bounds check remains):

| Subpackage | `checkfree fn` Count | Compiler-Proven Kernels | Security / Core Boundary Protected |
|---|---:|---|---|
| **`kboot-auth`** | 7 | `ct_eq`, `hex_nibble`, `b64url_val`, `role_rank`, `role_at_least`, `grant_allows`, `jwks_is_fresh` | Constant-time signature/hash compare (timing side-channel defense), Hex/Base64URL decoding, RBAC hierarchy, JWKS freshness |
| **`kboot-config`** | 5 | `level_name`, `hist_observe_us`, `w3c_is_lower_hex_nonzero`, `w3c_hex_nibble`, `w3c_parse_traceparent` | O(1) 8-bucket Prometheus latency histogram, W3C `traceparent` parser |
| **`kboot-ddd`** | 4 | `clip`, `error_http_status`, `tenant_id_valid`, `tenant_epoch_check` | Bounded string clipping, `DomainError`→HTTP status mapping, tenant ID & epoch fencing |
| **`kboot-cli`** | 4 | `cli_is_valid_ident`, `cli_is_safe_str_arg`, `cli_is_valid_version_id`, `cli_is_valid_logical_name` | Scaffolding code generators & CLI argument injection defense |
| **`kboot-validation`** | 4 | `is_valid_email_trimmed`, `is_valid_slug_trimmed`, `is_valid_uuid_trimmed`, `is_valid_alphanum_trimmed` | 128B bitmask LUT email, slug, UUID, and alphanumeric validators |
| **`kboot-http`** | 3 | `has_ctl_header_char`, `has_ctl_header_val_char`, `path_specificity` | HTTP header CRLF injection guard & route specificity scoring |
| **`kboot-mesh`** | 3 | `cb_allow_token`, `cb_record_success_impl`, `cb_record_failure_impl` | CircuitBreaker `Closed → Open → HalfOpen` fenced state transitions |
| **`kboot-orm`** | 3 | `is_safe_sql_ident`, `is_safe_sql_op`, `is_safe_sql_alias` | SQL identifier, operator, and alias allowlist injection defense |
| **`kboot-realtime`** | 2 | `ws_is_valid_utf8`, `ws_is_valid_close_code` | RFC 6455 WebSocket UTF-8 payload & close code validation |
| **`kboot-inertia`** | 1 | `is_safe_inertia_location` | Inertia external redirect open-redirect guard |
| **`kboot-queue`** | 1 | `cron_parse_nonneg` | 5-field Cron non-negative integer parser |
| **`kboot-workflow`** | 1 | `wf_is_terminal_status` | Workflow terminal-state immutability check |

---

## 3. Writing Provable Domain Policies in KBoot Services

Separate pure mathematical domain logic—billing, quotas, ledger invariants, state transitions, and authorization rules—from database I/O in `@CommandHandler`, and lock it with `struct invariant`, `nowrap fn`, and `requires`/`ensures`:

```k
// domain/billing_rules.k — Pure math domain layer (zero I/O, zero FFI; passes k verify --cross-check)
struct QuotaAccount {
    limit: i64 = 0,
    used: i64 = 0,
    reserved: i64 = 0,
    invariant budget_ok: limit >= 0 && used >= 0 && reserved >= 0
        && used + reserved <= limit && limit <= 1000000000,
}

nowrap fn try_reserve(acc: QuotaAccount, amount: i64) -> QuotaAccount, bool
    requires positive_req: amount > 0 && amount <= 1000000000
    ensures conservation: (!result_1 && result_0.used == acc.used && result_0.reserved == acc.reserved)
        || (result_1 && result_0.used == acc.used
            && result_0.reserved == acc.reserved + amount
            && result_0.used + result_0.reserved <= result_0.limit)
{
    if acc.used + acc.reserved + amount > acc.limit {
        return acc, false;
    }
    return QuotaAccount {
        limit: acc.limit,
        used: acc.used,
        reserved: acc.reserved + amount,
    }, true;
}

nowrap fn settle_reservation(acc: QuotaAccount, reserved_amt: i64, actual_amt: i64) -> QuotaAccount
    requires valid_settle: 0 <= actual_amt && actual_amt <= reserved_amt
        && reserved_amt <= acc.reserved
    ensures non_increasing_total: result.used + result.reserved <= acc.used + acc.reserved
    ensures exact_used: result.used == acc.used + actual_amt
{
    return QuotaAccount {
        limit: acc.limit,
        used: acc.used + actual_amt,
        reserved: acc.reserved - reserved_amt,
    };
}
```

### Unified CI Gate for KBoot Applications

Combine native K mathematical proofs with KBoot's TLA+ and cluster race suites:

```sh
# 1. Prove pure domain rules with zero external deps + anti-weakening lock + zero-FFI check
k verify --dir domain/ --stats --check-freeze domain/verify.lock
k claims domain/billing_rules.k --json --fail-on-assumed-ffi

# 2. Audit BCE and FFI boundaries on pure-K framework modules (kboot-orm explicitly isolates extern "sqlite3")
k check --bce-lines packages/kboot-auth/kboot_auth.k
k claims packages/kboot-auth/kboot_auth.k --json --fail-on-assumed-ffi

# 3. Run all 34 TLA+ distributed protocol proofs & 5-process race storms
make verify
make test-kpm-race
```

- **Domain & policy modules**: Target `default nowrap;` + `requires`/`ensures` + `struct invariant` + `--fail-on-assumed-ffi` to eliminate arithmetic overflows and invariant violations mathematically.
- **Infrastructure adapters** (`kboot-orm`, `kboot-http`, `kboot-queue`, `kboot-workflow`, `kboot-mesh`): Guard boundary parsers and state transitions with `checkfree fn`, and model-check multi-process protocols in `specs/tla/*.tla`.
- **Deep Internals**: For counterexample forensics and planted-mutant methodology across all 34 TLA+ specs, see [《KBoot via K》 Ch 19 · 34 TLA+ Specs & Forensics](../kboot-via-k/ch19-tla-methodology-and-counterexamples.md).
