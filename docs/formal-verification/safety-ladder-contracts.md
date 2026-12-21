# 01 · Safety Proof Ladder, Function Contracts & Struct Invariants

The K compiler ships a **zero-dependency, pure-K mathematical theorem prover** directly inside the `k` toolchain (`--solver builtin` by default, with optional `--solver z3` and `--cross-check` differential auditing). Developers need no external Z3, Coq, or Lean installation to statically prove bounds safety, abort freedom, well-founded termination, overflow freedom, struct invariants, and functional postconditions at compile time.

```sh
k check app.k          # Typecheck + BCE + checkfree/abortfree/total/nowrap + ensures proofs
k claims app.k --json  # Audit per-function compiler safety claims & reachable FFI assumptions
k verify app.k         # Self-closing 3-phase mathematical contract proofs (zero external deps)
```

---

## 1. The 8-Rung Safety & Proof Ladder

K layers static guarantees progressively. Every qualifier works both on individual functions and at module file scope via `default ...;`:

| Rung | Qualifier / Syntax | What the Compiler Proves Statically | Compile-Time Failure Condition |
|---:|---|---|---|
| **L1** | `checkfree fn` / `default checkfree;` | Every array/slice index and sub-slice range inside the function (and reachable callees) is provably in bounds (100% BCE) | Any remaining runtime bounds check |
| **L2** | `abortfree fn` / `default abortfree;` | Implies `checkfree`, plus no `abort()`, `exit()`, unproved `assert()`, empty `pop()`/`pop_n()`, bounded `push`/`append` overflow, negative `resize`, or unproved integer div/mod by zero (including `INT64_MIN / -1`) | Any reachable abort/trap path |
| **L3** | `total fn` / `default total;` | Implies `abortfree`, plus well-founded termination (bounded `for`, monotonic `while`, explicit `decreases`; rejects `loop {}`, `extern`, unproved recursion). `pure total fn` emits C `__attribute__((const/pure))` | Any non-terminating loop, FFI call, or unproved recursion |
| **L4** | `nowrap fn` / `default nowrap;` | Every integer arithmetic and shift operation is mathematically overflow-free across all inputs satisfying `requires` (discharged by K's built-in pure-K prover) | Any possible machine-integer overflow/wraparound |
| **L5** | `may_abort fn` | Explicit opt-out boundary inside a `default abortfree;` / `default total;` module (attributed in `k claims` and locked by `--freeze`) | — (audited & gated in CI) |
| **L6** | `requires` / `ensures` | Preconditions checked at every call site (eliminated when proved; retained as runtime guards at `export fn` C ABI boundaries) and postconditions proved on every return path | Unproved `requires` in `abortfree` or falsified/unknown `ensures` |
| **L7** | `struct invariant` | Checked on literal construction, `default(...)`, and tracked field mutations (including mutable `w: Window&` exits); automatically injected as preconditions on reads | Any construction, default, or write that can violate the invariant |
| **L8** | `par for` + `requires distinct(a, b)` | Counting range + `abortfree` body + no outer scalar mutation + injective affine writes `a * i + c` (`a != 0`) + statically disjoint slices; emits OpenMP / Clang / GCC parallel & SIMD pragmas | Any potential cross-iteration data race or alias |

> **Critical Soundness Rule (`S-004` Signed Division Trap)**: Proving `b != 0` alone is insufficient for signed integer division—`INT64_MIN / -1` traps on x86-64/ARM64. K's `abortfree` and `k verify` require proving `b > 0 || b <= -2 || (b < 0 && a >= 0)`.

---

## 2. Contracts (`requires` / `ensures`) & Overflow-Free `nowrap fn`

Annotate functions with labeled `requires` and `ensures` clauses (the return value is bound as `result`), and add `nowrap fn` when every integer operation must be mathematically overflow-free:

```k
// Financial & quota math: proves zero i64 overflow across all inputs and fee <= principal
nowrap fn calc_fee_cents(amount_cents: i64, bps: i64) -> i64
    requires valid_amount: 0 <= amount_cents && amount_cents <= 100000000000
    requires valid_bps: 0 <= bps && bps <= 10000
    ensures fee_bounded: 0 <= result && result <= amount_cents
{
    return (amount_cents * bps) / 10000;
}

nowrap fn sq_plus1(x: i64) -> i64
    requires bounded: -1000 <= x && x <= 1000
    ensures positive: result >= 1
{
    return x * x + 1;
}
```

### Seamless Compiler Integration & C ABI Defense

- **Automatic discharge during `k check` / `k build` / `k run`**: Nonlinear `ensures` (such as `x * x + 1 >= 1`) and `nowrap` obligations that exceed linear BCE are automatically discharged by K's built-in pure-K prover (`verify_native`), failing closed if unproved.
- **`export fn` C ABI entry guard**: Even when every internal K caller satisfies `requires`, an `export fn` always retains its runtime `requires` guard at the C ABI entry so external C/FFI callers cannot bypass contract preconditions.

---

## 3. `struct invariant`, Mutable References & Payload `enum` ADTs

### 3.1 Struct Invariants (`struct invariant`)

Embed business invariants directly in `struct` declarations so invalid states become unconstructible:

```k
struct Window {
    lo: i64 = 0,
    hi: i64 = 0,
    invariant ord: 0 <= lo && lo <= hi && hi <= 10000,
}

fn shift_window(w: Window, d: i64) -> Window
    requires 0 <= d && d <= 1000 && w.hi + d <= 10000
    ensures same_len: result.hi - result.lo == w.hi - w.lo
{
    // w's entry assumptions automatically include 0 <= w.lo <= w.hi <= 10000
    // Returning Window { ... } automatically proves ord & overflow freedom
    return Window { lo: w.lo + d, hi: w.hi + d };
}
```

Four closed enforcement sites (`S-008` closes field-mutation backdoors):
1. **Literal construction**: Every `Window { ... }` proves all `invariant` clauses.
2. **`default(T)`**: Default values must satisfy the invariant.
3. **Tracked mutations & `TY_REF` exits**: Mutating struct fields or returning with `w: Window&` re-proves the invariant; untracked reference field writes are rejected.
4. **Automatic read assumptions**: Receiving `w: Window` or `w: const Window&` injects `w`'s invariant into the prover's premises.

### 3.2 Mutable Reference Params (`T&`), `old(x)` & Aliasing Gate (`distinct`)

For functions mutating caller state via `T&`, the prover tracks pre-state `old(x)` separately from post-state `x`:

```k
fn credit_bounded(balance: i64&, delta: i64)
    requires 0 <= balance && balance <= 1000000
    requires 0 < delta && delta <= 100000
    ensures increased: balance == old(balance) + delta && balance > old(balance)
{
    balance += delta;
}
```

**Mutable Aliasing Gate (`S-019`)**: When a function accepts multiple reference/slice/array parameters and mutates at least one (e.g., `fn transfer(src: i64&, dst: i64&)`), both verifiers **fail closed** unless the signature declares `requires distinct(src, dst)`. Every call site is checked by BCE and `k verify`—including sub-field aliasing like `bump_pair(p.hi, p)`.

### 3.3 Payload `enum` ADTs & Path-Sensitive `match`

Both fieldless enums and scalar-payload variants (`Opt.Some { val: x }`) are supported across bodies, `requires`, and `ensures`, including path-sensitive `match` payload binders:

```k
enum ConnState { Idle, Open, Closed }

fn conn_step(s: ConnState, close: bool) -> ConnState
    ensures not_idle: result != ConnState.Idle
{
    return match s {
        Idle => if close { ConnState.Closed } else { ConnState.Open },
        Open => if close { ConnState.Closed } else { ConnState.Open },
        Closed => ConnState.Closed,
    };
}
```

---

## 4. Line-by-Line Audits (`k check --bce-lines` & `k claims`)

Inspect retained bounds checks and FFI trust boundaries before locking formal proofs:

```sh
# Report eliminated vs retained bounds checks per source line
k check --bce-lines app.k

# Export machine-readable safety claims (checkfree / abortfree / total / nowrap / may_abort / FFI)
k claims app.k --json

# Fail CI if any unexpected extern FFI assumption is reachable
k claims app.k --json --fail-on-assumed-ffi
```

Next: [02 · Loops, Inductive Recursion & V14–V24 Advanced Proofs](loops-recursion-and-advanced.md).
