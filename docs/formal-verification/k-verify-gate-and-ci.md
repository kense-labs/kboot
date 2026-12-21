# 03 · Self-Closing 3-Phase Proof Gate, Certificates & CI Audit

Two silent hazards undermine naive formal verification: **vacuous preconditions (`false ==> anything`)** and **tautological postconditions (`result == result`)**. `k verify` closes both by enforcing a mandatory 3-phase fail-closed gate backed by tamper-evident cryptographic proof certificates, anti-weakening freeze locks, and dual-solver differential auditing.

---

## 1. The Self-Closing 3-Phase Proof Gate

Every `ensures` clause passes three consecutive, non-skippable fail-closed phases:

| Phase | Internal Query | Question Checked | Hazard Blocked | Verdict Tier |
|---|---|---|---|---|
| **Phase 1 — Witness** | `K_WITNESS` | Does there exist at least one valid input satisfying `requires`? | Contradictory preconditions (e.g. `x > 10 && x < 5`) vacuously proving anything | `Vacuous` (fails build) |
| **Phase 2 — Planted Mutant** | `K_MUTANT` | Can a mutated return value or out-param violate `ensures`? | Tautological specs (e.g. `result >= result`) that never catch real bugs | `Weak-Spec` (fails build) |
| **Phase 3 — Universal Proof** | `K_PROOF` | Do all overflow, bounds, div-by-zero, loop/recursion VCs, and `ensures` hold for *every* input satisfying `requires`? | Unbounded mathematical correctness or a concrete counterexample | `SMT-Verified` / `Counterexample` / fail-closed `Unknown` |

> **Fail-Closed Guarantee**: Any `Vacuous`, `Weak-Spec`, `Counterexample`, `Unknown`, or `Timeout` causes `k verify` to exit non-zero and strictly refuses to issue a `--proof-cert`.

<!-- KB_LAB:k_verify_gate -->

---

## 2. Complete `k verify` & `k claims` CLI Reference

| Flag | Subcommand | Description |
|---|---|---|
| `--solver builtin\|z3` | `verify` | Choose the zero-dependency built-in pure-K prover (default `builtin`) or external Z3 |
| `--cross-check` | `verify` | Run **both `builtin` and `z3`** on every obligation and fail closed on any disagreement (flags `SMT-Verified` vs `Counterexample` as `CROSS-CHECK SOUNDNESS DISAGREEMENT`) |
| `--only <prefix>` | `claims`, `verify` | Filter audited/verified functions by qualified name prefix |
| `--dir <dir>` | `verify` | Recursively verify every `.k` file under `<dir>` (fails closed if any file fails or directory is empty) |
| `--json` | `claims`, `verify` | Emit structured JSON certificates, per-obligation verdict tiers, and counterexample models |
| `--stats` | `verify` | Print per-run function/obligation totals and timing (written to `summary.stats` under `--json`) |
| `--timeout <ms>` | `verify` | Per-obligation solver timeout in milliseconds (default `5000`) |
| `--no-cache` | `verify` | Bypass the SHA-256 verification cache in `K_HOME/verify-cache` |
| `--freeze <lock>` / `--check-freeze <lock>` | `verify` | Snapshot or verify SHA-256 hashes of all qualifiers (`checkfree`, `abortfree`, `total`, `nowrap`, `may_abort`), contracts, and FFI lists; any weakening fails with `ESCAPE_HATCH` |
| `--proof-cert <path>` | `verify` | Emit a tamper-evident SHA-256 proof certificate to `<path>` only when `final_ok == true` (protected by TLA+ `CertBindsAllSpecs`) |
| `--verify-cert <path>` | `verify` | **Offline cryptographic verification** of a `--proof-cert` against current source/contracts (zero solver invocations; validates `certificate_sha256`, `source_sha256`, and `contracts_sha256`) |
| `--emit-smt2 <dir>` | `verify` | Export exact per-obligation SMT-LIB2 audit scripts (`K_WITNESS`/`K_MUTANT`/`K_PROOF`) even when proving under `--solver builtin` |
| `--sarif <path>` | `verify` | Emit rich SARIF 2.1.0 report (5 rule descriptors, `clauseExpr`/`witness` properties, and `codeFlows` witness traces) for GitHub Code Scanning |
| `--emit-repro <dir>` / `--replay` | `verify` | Generate standalone runnable `.k` counterexample reproducers and optionally execute them via `k run --no-bce` |
| `--bmc` / `--unwind <N>` | `verify` | **Zero-dep built-in pure-K Bounded Model Checking** for loops without manual invariants (depth `<N>`, default `16`); strictly labeled `Bounded-Checked`, never conflated with unbounded `SMT-Verified` |
| `--emit-bmc <file.c>` | `verify` | Export self-contained C11 CBMC/ESBMC harness (scalars, structs + invariants, slices `K_BMC_UNWIND`, enums; passes `clang -std=c11 -Wall -Wextra -Werror`) |
| `--fail-on-assumed-ffi` | `claims` | Exit 1 if any `extern` FFI function is reachable |
| `--no-mutant-check` | `verify` | Skip Phase 2 `Weak-Spec` mutant check (debugging only; keep enabled in CI) |

---

## 3. Production CI/CD Verification Pipeline

```sh
# 1. Zero-dependency directory proof + stats + certificate + SARIF 2.1.0 + SMT-LIB2 audit scripts
k verify --dir src/ \
  --stats \
  --sarif build/verify.sarif.json \
  --proof-cert build/verify.cert.json \
  --emit-smt2 build/audit_smt2/

# 2. Pre-release offline cryptographic check (zero solver cost; blocks tamper/source drift)
k verify --verify-cert build/verify.cert.json src/billing.k

# 3. Anti-weakening contract lock (blocks weakened ensures, dropped nowrap/abortfree, new FFI)
k verify --freeze verify.lock src/billing.k
k verify --check-freeze verify.lock src/billing.k

# 4. Differential cross-check on critical financial/security modules (builtin vs Z3)
k verify --cross-check --stats src/billing.k

# 5. Auto-generate & replay concrete counterexample reproducers on failure
k verify --emit-repro build/repro --replay src/billing.k

# 6. Zero-FFI escape gate for pure-K domain modules
k claims --json --fail-on-assumed-ffi src/billing.k

# 7. Built-in pure-K Bounded Model Checking on invariant-free loops (strictly Bounded-Checked)
k verify --bmc --unwind 16 --json src/parser.k
```

---

## 4. Compiler Meta-Verification & Transparent TCB

The K compiler continuously meta-verifies its own prover, BCE domain, `restrict`/`par for` disjointness rules, cache protocol, and offline certificate verifier (`klang/verification/verify_all.py`):

- **44 Z3 SMT2 Soundness Theorems + 35 Planted Mutants** (`verification/bce_and_restrict.smt2`): Formally proves soundness across `S-001`–`S-035` and proves every theorem kills real regression mutants.
- **TLA+ / TLC Protocol Verification** (`verification/ClaimsCacheProtocol.tla`): 7 invariants, `queue=0`, 4/4 planted mutants caught (`CertBindsAllSpecs`, `VerifyCertDetectsTampering`, `CrossCheckDisagreementFailsClosed`).
- **65 Formally Verified Core Stdlib Modules** (`test/stdlib_verify.lock`): **281 `SMT-Verified` obligations** across 99 target groups verified on every CI build using zero-dependency `--solver builtin` (covering `math.checked`, `math.geom2d`, `math.interp` smoothstep SOS, `math.kalman` contraction, `security.rbac` `~x` masks, `collections.ringbuf`, `storage.wal`, `resilience`, `diag.pprof`, and more).
- **Explicit TCB Boundaries**: Host C compiler, OS kernel, stack/heap limits, and `extern` FFI declarations explicitly reported by `k claims` remain transparent trust assumptions.

Next: [04 · Formal Engineering in KBoot: 38 `checkfree` Kernels & TLA+ Dual-Track Assurance](kboot-formal-architecture.md).
