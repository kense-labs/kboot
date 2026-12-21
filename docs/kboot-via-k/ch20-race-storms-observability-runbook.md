# Chapter 20 · Multi-Process Race Storms, L1 Observability (`203M ops/s`) & Ops Runbook

Formal proofs verify protocol logic; live multi-process stress suites and zero-overhead observability prove that the compiled machine code holds up under real OS kernels, real NVMe latency, and live traffic spikes. This closing chapter explains why `kboot_config::Metrics` beats Rust's FNV-1a `HashMap` by **2.01x** (`203.25M ops/s`), details W3C/OTLP tracing and deterministic feature flags, and concludes with a production operations runbook.

---

## 20.1 Why L1d Open-Addressed `Metrics` Hits `203.25M ops/s` (2.01x vs Rust `HashMap`)

Benchmarking 64-key metric increments (`metrics_inc_64`) on Apple Silicon ARM64 shows:
- Rust FNV-1a `HashMap`: `101.26M ops/s` (~9.88 ns/op)
- **KBoot `kboot_config::Metrics`**: **`203.25M ops/s`** (~4.92 ns/op — **2.01x faster**)

Three hardware factors explain that 5-nanosecond gap:
1. **Single L1d working set (`< 8 KiB`)**: `root struct Metrics` (`packages/kboot-config/kboot_config.k:545`) stores all entries in one contiguous array indexed by a power-of-2 bitmask (`hash & (cap - 1)`). Linear probing stays inside the exact same 64-byte L1d cache line—zero control-byte SwissTable SIMD shuffle overhead for small 64-metric tables and zero heap bucket pointers.
2. **Zero temporary key allocations**: `kboot_config::metric_inc(m, "orders_create_total", 1)` hashes the static `.rodata` slice directly without constructing a heap `String` or running SipHash-1-3 randomization rounds.
3. **Flat logarithmic `LatencyHistogram` (`kboot_config.k:697`)**: Records latency observations into fixed `i64` bucket counters and streams Prometheus text exposition directly into `Response` with zero per-scrape object allocation.

---

## 20.2 W3C `traceparent`, RAII `SpanGuard` & Zero-Churn `OtlpBatcher`

```k
// End-to-end W3C trace propagation + RAII SpanGuard + Prometheus metrics
let tc = kboot_config::w3c_child_context(req.header("traceparent"));
var out_tp: u8[>..] = [];
kboot_config::w3c_format_traceparent(tc, out_tp);
let _ = resp.header("traceparent", out_tp[..]);

using var span = kboot_config::span_start("orders-api", "orders.create", tc);
let t0_ns = clock_ns();
let order, err = await kboot_ddd::dispatch_command<kboot_models::Order>(ctx, cmd);
let elapsed_us = (clock_ns() - t0_ns) / 1000;

kboot_config::metric_inc(metrics, "orders_create_total", 1);
if !err.is_ok() {
    kboot_config::span_mark_error(span, err.code[..]);
    kboot_config::metric_inc(metrics, "orders_create_errors_total", 1);
}
let _ = kboot_config::span_finish_into(span, otlp_batcher);
```

- `kboot_config::w3c_child_context` (`kboot_config.k:1334`) validates incoming `00-<32hex>-<16hex>-<flags>`, preserves `trace_id`, and mints a CSPRNG child `span_id` (falling back cleanly to a fresh root context if absent or malformed).
- `kboot_config::OtlpBatcher` (`kboot_config.k:1037`) packs finished spans into OTLP JSON via `otlp_batch_render_json` inside one flat buffer.

---

## 20.3 Deterministic Progressive Rollouts & Emergency Kill Switches (`FeatureFlagSet`)

`kboot_config::FeatureFlagSet` (`kboot_config.k:1444-1545`) evaluates flags in O(1) RAM with zero external SaaS network hops:

```k
var flags = kboot_config::FeatureFlagSet { .. };
let _ = kboot_config::flag_load_from_config(flags, cfg, "FLAG_");
let _ = kboot_config::flag_set(flags, "checkout_v2", true, 10);  // Stable 10% deterministic cohort

if kboot_config::flag_is_enabled(flags, "checkout_v2", user_id[..]) {
    // Serve v2 checkout flow
}

// Instant emergency kill switch: overrides all rollout percentages and allowlists
let _ = kboot_config::flag_kill(flags, "checkout_v2", true);
```

Because `kboot_config::flag_rollout_bucket(flag_key, subject_id)` hashes `(flag_key, subject_id)` deterministically into `0..99`, users never flicker across pods without sticky load-balancer sessions.

---

## 20.4 Live Multi-Process Stress Suites (`test-kpm-race`, `test-fuzz`, `test-soak`, `ci-kact`)

| Target | Command | Hardware / OS Kernel Interactions Verified |
| :--- | :--- | :--- |
| **5-Process `kpm` Race Storm** | `make test-kpm-race` | 5 simultaneous OS processes hammering one SQLite WAL file across `DistributedLock`, `JobQueueLease`, `IdempotencyInbox`, `QuotaReservation`, and `OptimisticLock` CAS — 0 unhandled `SQLITE_BUSY`, 0 double-claims |
| **Adversarial Protocol Fuzzing** | `make test-fuzz` | Malformed HTTP/1.1 frames, CL/TE smuggling payloads, oversized Gzip zip bombs, deep JSON nesting, fragmented WebSockets, and mutated JWT/TOTP tokens — 0 panics, 0 leaks |
| **Sustained Soak & Drain** | `make test-soak` | Continuous Keep-Alive + Gzip + SSE traffic under concurrent `SIGTERM` graceful drains — 0 dropped in-flight responses, flat RSS |
| **Local GitHub Actions CI** | `make ci-kact` | Runs all 5 `.github/workflows/ci.yml` jobs locally via `kact` (`pure-k-check`, `kboot audit`, 13 packages + 4 examples + fuzz, all 34 TLA+ specs, docs site 0 broken links / 0 unresolved symbols) |

---

## 20.5 Production Diagnostics & SLO Runbook

| Symptom / Pre-Deploy Check | Command / Endpoint | Root Cause & Actionable Verification |
| :--- | :--- | :--- |
| **Architecture & naming audit** | `kboot audit` | Fails on any SQL/ORM call inside `kboot_routes::*` or invalid `@Command`/`@Query`/`@DomainEventMeta`/`@Table`/`@JsonName` conventions |
| **Toolchain & lockfile check** | `kboot doctor` | Verifies `klang >= 0.8.3`, native `sqlite3`/TLS symbols, `kpm` supervisor, and `k.lock` consistency |
| **Kubernetes liveness vs readiness** | `GET /healthz` vs `GET /readyz` | `/healthz` stays `200` unless process wedged; `/readyz` flips to `503` immediately on `SIGTERM` drain or failing `@HealthCheck` |
| **P99 latency spikes / saturation** | `GET /metrics` | Correlate `LatencyHistogram` p99 with `PgAsyncPool` (`active`/`idle`/`timeouts`), `Bulkhead` (`waiters`/`rejected`), and `CircuitBreaker` transitions |
| **Boot refusal: `migration_checksum_drift`** | Startup logs | Historical `.sql` migration was edited; restore original verbatim and append a forward migration using `UpgradeRollback` (`expanding -> verified -> idle`) |
| **Repeated job retries / zombie reclaims** | Inspect `_kboot_jobs.lease_epoch` | Handler p99 exceeds `lease_ms`; raise `lease_ms` or split per-job batch size |
| **Pool depletion during cancel storms** | Check `PgAsyncPool` evictions | Ensure every async tx scope calls `pg_async_lease_apply_tx(lease, tx)` before `pg_async_lease_release` and tune PG `idle_in_transaction_session_timeout` |

---

Back to **[《KBoot via K》 Preface & 20-Chapter Reading Map](index.md)** · Explore **[31/31 Benchmarks vs Rust →](../benchmarks.md)**
