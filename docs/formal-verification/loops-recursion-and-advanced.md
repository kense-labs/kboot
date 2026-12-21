# 02 · Loops, Inductive Recursion & V14–V24 Advanced Proofs

Beyond function preconditions and postconditions, K's built-in pure-K prover natively handles **Hoare loop induction, Zero-TCB Houdini synthesis, sound direct and mutual recursion, 2-variable nested quantifiers, zero-dependency finite-float Real contracts, flow-sensitive nullable references, multi-return contracts, and race-free `par for` loops**.

---

## 1. Inductive Loops (`invariant`, `decreases`, Early Exits) & Zero-Cost `ghost`

`k verify` decomposes every `while` / `for` loop into five independent, fail-closed Hoare verification conditions (VCs):

1. **Base Case**: `invariant` must hold on loop entry;
2. **Preservation**: Assuming `invariant && cond`, one loop iteration must re-establish `invariant`;
3. **Termination**: `decreases >= 0` on entry and `0 <= decreases' < decreases` on every back-edge;
4. **Body Safety & Early Exit**: All bounds, divisions, overflows, and `assert`s hold inside the body; early `return` must prove `ensures`, and `break` / `continue` must satisfy their target invariants;
5. **Normal Exit**: Post-loop code only sees `invariant && !cond` (never leaking interior loop assumptions).

Variables declared with `ghost let` / `ghost var` or blocks inside `ghost { ... }` participate only in typechecking and mathematical proofs—they **cannot leak into or mutate runtime state and emit zero bytes of machine code**:

```k
fn binary_search(xs: const i64[:], key: i64) -> i64
    requires xs.len <= 1000
    ensures found_ok: result < 0 || (0 <= result && result < xs.len && xs[result] == key)
{
    var lo: i64 = 0;
    var hi: i64 = xs.len;
    ghost var steps: i64 = 0;
    while lo < hi
        invariant 0 <= lo && lo <= hi && hi <= xs.len && steps >= 0
        decreases hi - lo
    {
        ghost { steps += 1; }
        let mid = lo + (hi - lo) / 2;
        if xs[mid] == key { return mid; }
        if xs[mid] < key { lo = mid + 1; } else { hi = mid; }
    }
    return -1;
}
```

### Zero-TCB Template Houdini (Annotation-Free Loop Synthesis)

For `for` and `while` loops with omitted or partial manual `invariant` clauses (`S-024` / `S-028`), the builtin prover automatically runs **Zero-TCB Template Houdini** (including automatic well-founded termination synthesis for `while` loops):
- Every synthesized candidate invariant is **independently re-verified** by the full Hoare Base + Preservation + Termination VCs before being trusted;
- Zero TCB growth: if the candidate set cannot close the proof, the prover fails closed with `Unknown`.

---

## 2. Sound Direct & Mutual Inductive Recursion (`recursive fn` + `decreases`)

Direct and mutually recursive functions (`f <-> g`) are verified by **well-founded strong induction** backed by call-graph reachability detection (`S-015` / `S-016`):

1. Every function in a recursive or mutually recursive cycle **must** declare an explicit `decreases` measure (failing closed otherwise, eliminating circular self-proofs on non-terminating `f(x) = g(x) = f(x)`).
2. Entry proves `decreases(params) >= 0`.
3. Every recursive call site proves `requires(args)` **and** strict descent `0 <= callee.decreases(args) < caller.decreases(params)` **before** assuming the inductive hypothesis `ensures(args, call_result)`.

```k
recursive fn tri_sum(n: i64) -> i64
    requires 0 <= n && n <= 1000
    ensures closed: 2 * result == n * (n + 1)
    decreases n
{
    if n == 0 { return 0; }
    return n + tri_sum(n - 1);
}
```

---

## 3. `spec fn`, 2-Variable Nested Quantifiers, `swap` Frames & Race-Free `par for`

- **`spec fn`**: Pure mathematical specification oracle erased from compiled code (supports scalars, sub-slices, and scalar structs).
- **1-Var & 2-Var Nested Quantifiers (`S-032`)**: Built on McCarthy `select`/`store` array theory, piecewise boundary splitting, and Omega-test min-fill-in Fourier-Motzkin elimination—natively proving on `--solver builtin`:
  - Sortedness: `forall(i in 0..xs.len) forall(j in i+1..xs.len) xs[i] <= xs[j]`
  - Binary-search exact absence: `result == -1 && forall(k in 0..xs.len) xs[k] != key`
  - `swap(xs, i, j)` array-frame preservation (all untouched indices equal `old(xs[k])`)
- **`prove(cond)`**: Zero-runtime-cost compile-time assertion discharged directly by BCE.
- **Race-Free `par for`**: Statically checks counting range + `abortfree` body + no outer scalar mutation + injective affine write `a * i + c` (`a != 0`) + `requires distinct(dst, src)`, then emits `#pragma omp parallel for`, `#pragma clang loop vectorize(enable)`, and `#pragma GCC ivdep`:

```k
fn par_add1(dst: i64[:], src: const i64[:])
    requires dst.len == src.len
    requires distinct(dst, src)
{
    par for i in 0..dst.len {
        dst[i] = src[i] + 1;
    }
}
```

---

## 4. V14–V24 Advanced Proof Capabilities

K's built-in pure-K prover (`--solver builtin`) combines a **64-variable exact `I128` polynomial engine** with **scaled-Real LRA/FM + McCormick/SOS envelopes**, matching external `--solver z3` across all features:

| Milestone | Capability | Proof Mechanism & Soundness Guarantee |
|---|---|---|
| **S-017 / S-018** | Mutable Call Havoc & All-Specializations Generics | Verifies callee `requires`, havocs mutable `T&`/slice args, binds `old(...)` in callee `ensures`; generic functions verify **every live specialization** (preventing a safe `i64` instance from masking a wrapping `u8` instance) |
| **S-020** | Contractless `pure fn` `spec_ok` Predicates | Generates companion safety predicates so runtime calls to helper `pure fn`s never bypass div-by-zero or overflow checks |
| **S-022** | Flow-Sensitive Nullable Refs (`T&?`, `Struct&?`) | Modeled as `(is_some: Bool, val: T)` narrowed across `if p`, `p ?? fallback`, and `!= null`; unguarded deref emits a failing non-null VC |
| **S-023** | Multi-Return Contracts & Exact Wrapping `as!` | Multi-return functions (`-> i64, bool`) bind `result_0..result_7` and propagate across destructuring `let q, ok = ...`; `as!` uses exact two's-complement modulo semantics while `as` enforces range VCs |
| **S-024** | Nested Scalar Structs & Sub-Slices `xs[lo..hi]` | Enforces inner + outer `struct invariant` across chained writes (`r.origin.x += dx`); sub-slices prove `0 <= lo <= hi <= xs.len`, `sub[k] == xs[lo + k]`, and disjoint partitions `distinct(xs[0..mid], xs[mid..xs.len])` |
| **S-025 / S-026** | **Zero-Dep Builtin Finite-Float `Real` Contracts** | Runs natively on `--solver builtin` via exact scaled-Real Fourier-Motzkin + FM-tightened McCormick bilinear envelopes + convex-combination hull + float `struct invariant` (`AABB2`, `lerp_f64`). Unguarded floats fail closed as `Unknown`; float div-by-zero yields `Counterexample` |
| **S-027** | Growable/Bounded Containers & SoA Struct Slices | Models `T[>..]` / `T[..N]` (`push`/`pop`/`pop_n`/`clear`/`len`/`cap`/`old(buf.len)` capacity & underflow VCs), fixed-array struct fields (`Ring8 { data: i64[8] }`), and SoA struct slices (`Point[:]` read/write with automatic `struct invariant` re-verification) |
| **S-028** | 64-Var Solver, Variable Shifts & Bitwise Axioms | 64 symbolic variables; `x << k` / `x >> k` enforce `0 <= k < 64` VCs; non-negative bitwise range axioms (`x & y`, `x \| y`, `x ^ x == 0`) & composite struct/enum `==`/`!=` |
| **S-031** | Control-Flow Completeness (`defer` / CPS / `guard`) | LIFO `defer` unwinding on normal exit, early `return`, `break`, and `continue`; continuation-stack CPS for nested void/value early returns (unlocking circuit-breaker state machines); full compound/inc-dec lvalues |
| **S-033** | Scaled-Ratio Div, Native `min/max/abs/clamp`, Float SOS / Kalman & Exact `~x` | Proves `0 <= (part * 10000) / total <= 10000`, native `std::min`/`max`/`abs`/`clamp` (with `abs(INT64_MIN)` guard), cubic Hermite `smoothstep` SOS (`0 <= t^2*(3-2*t) <= 1`), Kalman gain & posterior variance contraction (`0 <= P/(P+R) <= 1`, `0 <= (1-K)*P <= P`), and exact `~x` |

### Combined Example: Nested Structs + Multi-Return + Nullable Reference

```k
struct Point {
    x: i64 = 0,
    y: i64 = 0,
    invariant nn: x >= 0 && y >= 0,
}

struct Rect {
    origin: Point = Point {},
    w: i64 = 1,
    invariant pos: w > 0,
}

fn checked_div(a: i64, b: i64) -> i64, bool
    requires 0 <= a && a <= 1000 && 0 <= b && b <= 1000
    ensures ok_div: (!result_1 && b == 0 && result_0 == 0)
        || (result_1 && b > 0 && result_0 == a / b && result_0 >= 0)
{
    if b == 0 { return 0, false; }
    return a / b, true;
}

fn read_opt(p: const i64&?, fallback: i64) -> i64
    requires fallback >= 0 && (p == null || (p >= 0 && p <= 1000))
    ensures exact: (p != null && result == p) || (p == null && result == fallback)
{
    return p ?? fallback;
}
```

Next: [03 · Self-Closing 3-Phase Proof Gate, Certificates & CI Audit](k-verify-gate-and-ci.md).
