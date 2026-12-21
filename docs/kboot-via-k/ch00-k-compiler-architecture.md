# Chapter 0 · K Compiler Architecture & Compilation Pipeline

To understand how KBoot packs an entire full-stack framework into a **237 KB** stripped native binary with **zero C/C++ wrappers, zero runtime reflection, and zero GC** while hitting **1.007M rps**, we must first open the hood of the **K compiler (`klang`)**. K is a **100% Pure-K self-hosted systems language** (`klang/src/k/compiler/`, 0 C++ files, bootstrapped via `bootstrap/k_selfhost.{c,h}`), driving four execution paths—native C11 AOT, experimental Apple Silicon AArch64 Mach-O, WASI Preview 1 WebAssembly, and in-process TinyCC JIT—from one checked AST. This chapter dissects every compiler pass from front-end arena design to hardware-aware code generation and runtime virtual stacks.

---

## 0.1 Compiler Architecture & Six DDD Bounded Contexts

The K compiler separates responsibilities across six clean bounded contexts shared identically by the CLI and the Language Server (`k lsp`):

| Bounded Context | Pure-K Modules | Core Responsibilities |
|---|---|---|
| **Program Loading** | `lexer.k`, `parser.k`, `program.k` | Source loading (UTF-8 BOM stripped), offline/cached import-graph post-order traversal, global init ordering, IDE error recovery |
| **Name Resolution** | `resolve.k` | Struct/enum/generic/alias resolution anchoring unqualified names to their lexical namespace `ns` |
| **Semantics & Whole-Program Specialization** | `tc_*.k` (`TypeCheck`) | Call-graph-ordered checking, per-specialization body cloning (`FnSpec`), static reference-root provenance & lifetime checking |
| **Optimizer** | `opt.k` | Constant propagation/folding, hot/cold inlining, recursive base-case inlining, accumulator TRE, `min`/`max` reassociation & loop shaping |
| **BCE & Built-In Theorem Prover** | `bce.k`, `verify_native.k`, `verify_smt.k` | Difference-constraint Bellman-Ford bounds elimination (`checkfree`/`abortfree`) + 64-var `I128` zero-dep prover (`nowrap`/`k verify`) |
| **Codegen & Runtime** | `cg_*.k`, `jit.k`, `src/runtime/` | Packed layouts, by-member calling convention, compile-time bounded virtual data stacks, in-place construction, `libdivide`, `simd fn`, automaton `MergeSpecs` |

### Append-Only `Ast` Arena & 64 MB Compiler Thread Stack

- **Zero-Destructor Append-Only `Ast`**: Every syntax node, type expression, symbol, `VarDef`, instantiation, and `FnSpec` lives in append-only tables with zero per-object destructors. Type expressions are shared templates; function bodies are cloned per specialization (`Node::Clone`) while preserving `Node::origin` back to source tokens for exact diagnostics and `k lsp`.
- **64 MB Dedicated Compiler Stack (`RunOnCompilerStack`)**: Because the typechecker specializes recursively along the call graph while OS main-thread stacks default to 1–8 MB, the driver executes all passes through C emission (and TinyCC parsing) on a dedicated 64 MB virtual-address thread stack (committing physical pages only as reached), returning to the main thread for macOS windowing and JIT execution.
- **Decoupled Optional Microkernel**: `Cordis` (`extensions/cordis/`) defaults to `K_ENABLE_CORDIS=OFF`, keeping the core compiler completely self-contained.

---

## 0.2 Seven-Stage Compilation Pipeline

```mermaid
flowchart LR
    S1["1. Parse<br/>lexer.k / parser.k<br/>Append-only Ast"] --> S2["2. Resolve<br/>resolve.k<br/>Aliases & Namespaces"]
    S2 --> S3["3. Typecheck<br/>tc_*.k<br/>Call-Graph FnSpec<br/>Roots & Lifetimes"]
    S3 --> S4["4. Optimize<br/>opt.k<br/>Hot/Cold Inline · TRE<br/>Loop Shaping"]
    S4 --> S5["5. BCE + Prover<br/>bce.k / verify_native.k<br/>Diff-Constraints · 64-Var"]
    S5 --> S6["6. Codegen<br/>cg_*.k<br/>Data Stacks · Dst<br/>MergeSpecs"]
    S6 --> S7["7. Backend<br/>C11 AOT (-O3 --lto)<br/>ARM64 / WASI / TCC JIT"]
```

Two front-end engineering decisions matter directly to KBoot codebases:
1. **Early Desugaring**: `guard cond else { ... }` lowers directly into a flat `if` in the parser (emitting the continuation into the enclosing block without extra braces—preventing long guard chains from tripping MSVC's 128-brace or Clang's 256-brace limits). `defer` registers on the enclosing `CScope` and unwinds in LIFO order on every exit (`return`, `break`, `continue`, fallthrough).
2. **IDE-Grade Error Recovery**: On syntax errors, `Resync` uses the lexer's open-brace depth (`DepthBefore`) to skip cleanly to the next statement boundary while retaining already-parsed members and incomplete `.` nodes (`Dot::incomplete`) so `k lsp` completions remain live.

---

## 0.3 Call-Graph Specialization (`FnSpec`) & Reference-Root Provenance

Instead of runtime vtables, heap-allocated closures, or tracing GC, K performs **whole-program specialization in call-graph order** starting from global initializers, `main`, `thread_fn`, and `export fn`:

| `FnSpec` Key Field | What It Captures | Hardware & Architecture Payoff |
|---|---|---|
| `argtypes` / `bindings` | Concrete argument types & inferred/explicit type variables | Full monomorphization, zero boxing, zero vtables |
| `roots` (`RootArg` per param) | Reference/slice **root class**, scope `depthkey`, writability, `reusable` pool origin | Static lifetime & alias proof without borrow-checker lifetime annotations or GC |
| `fnvals` / `lexparent` | Bound function-value identity (block or named fn) & lexical environment | Closures/higher-order calls splice inline (`EmitFvCall`), zero heap closure frames |
| `litparams` / `narrowedenv` | Compile-time literal args & narrowed optional refs `T&?` | `const for` and null-narrowing propagate across call boundaries |
| `envreads` / `needs` | Free-variable pre-state & enclosing `return ... from` target spec | Zero-table non-local returns |

### Exact Roots (`RGF_EXACT` + `RGF_CONCRETE`) & C `__restrict`

- An **exact root** asserts storage identity, whereas an **inexact root** is strictly an outlives bound.
- `RootArg::exact` and `RootArg::concrete` are ANDed across every call site reaching a specialization. When two distinct positive root classes satisfy `RGF_EXACT && RGF_CONCRETE` with no global/capture aliasing (soundness-proved via Z3 theorem & mutant `S-001`), codegen emits C **`__restrict`**, unlocking aggressive register caching and vectorization in Clang/LLVM.

---

## 0.4 The Optimizer (`opt.k`): iCache Protection & Loop Shaping

`Optimizer` rewrites live specializations in place before BCE and codegen under one strict invariant: **never alter release results and never fold away a runtime trap (div-by-zero, failing `as`, OOB index)**.

1. **Cold-Branch Isolation (`K_NOINLINE`)**: Guard `else` paths and branches ending in `return`/`break`/`abort`/`exit` are tagged `colddepth`. Large callees used once inside cold error paths are denied single-use inlining and marked `K_NOINLINE` in C—stopping the C compiler from bloating hot L1i code with rare error handlers.
2. **Nesting & Expression Spill Caps**: Enforces `MAXNEST = 64` C block nesting during inlining and spills scalar subexpressions at `SPILLDEPTH = 32`, preventing quadratic memory blowup on deep call chains and avoiding Clang `-fbracket-depth=256` / MSVC C1061 failures.
3. **Recursive Base-Case Inlining (`BaseCaseInliner`)**: Expands leading `if c { return e; }` checks at recursive self-call sites, cutting **50%** of function calls on full tree traversals.
4. **Accumulator Tail-Recursion Elimination (`TailRecursion`)**: At `-O1+`, converts single-integer self-recursion of the form `E op self(args)` for associative ops (`+ * & | ^`) into `var acc = identity; loop { ... }`.
5. **`min`/`max` Reassociation (`Reassociator`)**: Moves loop-carried dependent operands to the end of `min`/`max` reduction chains, shortening the critical dependency path in DP/edit-distance loops.
6. **Loop Shaping (`LoopShaper` → `GenBlocked`)**:
   - **`stripk` (`K ∈ 2..16`)**: Unrolls loops computing `i % K` into `K`-wide blocks replacing `i % K` with compile-time lane `l`, keeping `T[K]` in registers (turning SHA-256's 8-word schedule into 2 SSE/NEON vectors);
   - **`sumred` (`K = 8`)**: Evaluates 8 float terms into a local vectorizable buffer, then accumulates into `s` in exact original order—**bit-identical IEEE-754 results with full SIMD**;
   - **`lenbound <= 8` unrolling & `While::countdown`**: Unrolls tiny bounded loops into straight-line code and converts `while (v > 0) { v--; }` into upward-counting `for` loops for Clang's induction recognizer.

---

## 0.5 Difference-Constraint BCE (`bce.k`) & Built-In Prover (`verify_native.k`)

K's `checkfree fn` and native formal verification live directly in Stage 5:

### 1. Flow-Sensitive Difference-Constraint Domain (`bce.k`)
- **Shortest-Path Proof Graph**: Tracks `l <= r + c` facts (capped at `MAXFACTS = 200` per state) and answers bounds queries via saturating **Bellman-Ford shortest paths (`Dist`)**. The global axiom `0 <= len <= 2^48` proves `len - 1`, `i + 1`, and `len + len` never overflow.
- **Generation-Tagged Bases**: Every variable or length base carries a generation `(v, g)`. Writes advance generations instead of erasing history; `push` bridges `old <= new` (`ExactLenStep`: `new == old + k`) while `pop` kills, so bounds established before `push` stay valid afterward.
- **Scaled `Lin` Bases & `QuotBack`**: Relates `x * m`, `x << k`, `x >> k`, `x / m` across operands (proving `r[2*i+1]` when `r.len == 2*n` and `flags[j >> 5]`) and propagates bounds backward from `resize((n + 31) >> 5)`.
- **3-Pass Loop Analysis & `Phi` Meet**: Runs `kills` → `recording` (monotonic `v >= 0` / `v <= len` invariants) → formal walk per loop, and computes bidirectional shortest-path `Meet`/`Phi` facts at branch joins.

### 2. Seamless Hand-Off to Built-In Pure-K Prover (`verify_native.k`)
- Nonlinear `ensures`, `nowrap fn`, `struct invariant`, 2-variable quantifiers, and finite-float contracts beyond linear BCE are discharged natively by K's **64-variable `I128` polynomial + scaled-Real Fourier-Motzkin + McCormick envelope** engine via the 3-phase fail-closed gate (`K_WITNESS` → `K_MUTANT` → `K_PROOF`). See [Native Formal Verification](../formal-verification/safety-ladder-contracts.md).

---

## 0.6 Hardware-Aware Codegen & Runtime (`cg_*.k` & `src/runtime/`)

Seven backend engineering choices directly power KBoot's 31/31 head-to-head sweep against Rust's fastest stack:

### 1. `#pragma pack(1)` Layouts & Inline `<= 256B` `k_memeq` / `k_memcpy`
- Fixed-size aggregates pack with zero implicit tail padding. `k_memeq` and `k_memcpy` inline overlapping word loads up to `16 B` and 16-byte loops up to `256 B` (calling `memcmp`/`memcpy` only beyond `256 B`), speeding up ~60-byte key lookups and string building by **~20%**.

### 2. By-Member Calling Convention (`ParamFields`)
- Slices `{data, len}`, fat refs `k_rref {hdr, stk}`, and pools `k_pref {hdr, stk, fl, flstk}` are **exploded into separate scalar C register parameters** instead of passed as struct aggregates.
- **Why this matters**: Windows x64 (>8 B) and AArch64 (>16 B) pass struct values via hidden pointers to caller stack copies, forcing Clang to reload slice metadata after every byte store (alias hazard) and causing store-forwarding stalls (once consuming 50% of a recursive-descent parser's runtime). By-member passing keeps slice headers purely in registers.

### 3. Compile-Time Bounded Virtual Data Stacks (`K_STACK_RESERVE` + `K_STACK_GAP`)
- Growable locals (`u8[>..]`) never touch `malloc`/`free`. Each thread allocates a block of virtual-memory data stacks—each reserving **`2 GB`** (`K_STACK_RESERVE`, demand-paged on write) followed by an unmapped guard gap (`K_STACK_GAP`).
- Functions receive a hidden integer `k_sp` and index their stacks statically via `K_STACK(k_sp + k)`. The compiler computes the exact maximum concurrent stack count across the call graph at compile time (`BoundStacks`, capped at `K_MAX_STACKS = 1024` with zero runtime check), and uses `K_STACK_BUDGET` (`32 TB`) to safely bound `hardware_threads()`.
- Scope exit and `defer` restore stack watermarks in one pointer write; `os.trim_memory` returns unused pages via `MADV_DONTNEED` (Linux), atomic `MAP_FIXED` (macOS), or decommit (Windows).

### 4. In-Place Construction (`Dst`), NRVO & `_er` Element-Run Twins
- Every value expression compiles against a target destination `Dst` (C lvalue or stack top), forwarded through all control-flow branches.
- For variable-length array returns, codegen emits a companion **`_er` (element-run) twin** that writes raw elements + count straight onto the caller's stack top, making `v.append(f())` completely zero-copy.

### 5. Loop-Invariant `libdivide` Magic, Speculatable `&&`/`||` & Multi-Version `simd fn`
- **Loop Divisor Magic (`k_divu_gen` / `k_divu32_gen`)**: Hoists loop-invariant unsigned/non-negative `/` and `%` into multiply-shift magic constants—unlocking vectorized 32×32 high-mul (**4.3×–7×** faster loops).
- **Branch Chains vs Speculatable `&&`/`||`**: Emits zero-flag branch chains for control conditions, and automatically converts side-effect-free, BCE-proven RHS operands inside straight-line loops to `&`/`|` (**5.4×** faster via SIMD if-conversion) while keeping short-circuit jumps on early-exit loops.
- **Explicit Multi-Version `simd fn` & `K_VEC`**: Dispatches baseline / AVX2 / AVX-512 via inline `cpuid` + `xgetbv` (verifying OS YMM/ZMM save state) cached with a relaxed atomic; disables implicit FP contraction (`#pragma clang fp contract(off)`) for cross-platform bit-exactness while opting in explicitly via `math::mul_add`; emits GCC vector ops (`k_vf64_4`) for pure-float 2/4/8/16-lane aggregates.

### 6. Automaton-Minimization `MergeSpecs` (Why KBoot Strips to `237 KB`)
- Whole-program specialization creates distinct `FnSpec`s for different reference roots that often emit identical C text. After codegen, `MergeSpecs` (`codegen_merge.h`) strips self-references and long-distance return IDs and refines equivalence classes via **DFA minimization**, keeping one body per equivalence class and rewriting all call sites.
- On a recursive-descent JSON parser, `MergeSpecs` cuts emitted C by **23%**; across KBoot's routes, repositories, and handlers, it collapses isomorphic specializations so the entire stripped binary fits inside **237 KB** (100% L2-resident).

### 7. Zero-Header Dynamic Library Binding (`extern "lib"`)
- For `extern "sqlite3" { ... }`, the compiler needs zero C headers and zero `-lsqlite3` link flags: it emits static function pointers `k_dl<N>_<symbol>` plus read-only `k_dllibs[]` and `k_dlbinds[]` tables resolved at startup by `k_dl_bind`. This is how KBoot achieves **0 C/C++ files and 0 SDK headers** across macOS, Linux, and Windows.

---

Next: **[Chapter 1 · AOT Native Codegen, 237 KB L2 Footprint & iCache Physics →](ch01-aot-binary-icache-execution.md)**
