# Chapter 4 · Compile-Time Metaprogramming, Zero-Proxy AOP & `@Injectable` DI

Enterprise frameworks typically rely on runtime reflection (JVM `Method.invoke`, CLR `Expression.Compile`) and dynamic bytecode proxies (CGLIB / Castle DynamicProxy) to deliver declarative routing, AOP, and dependency injection. At the hardware level, dynamic proxies add an extra heap allocation per bean, pollute the CPU Indirect Branch Predictor (BTB), break self-invocation, and block LLVM/JIT cross-method inlining. This chapter dissects how KBoot achieves identical ergonomics completely at compile time.

---

## 4.1 `const for` Specialization & Dead-Branch Elimination

When KBoot compiles a service, K's compiler evaluates `const for` over `decorated<D, namespace Scope>` and `fields<T>` **before LLVM code generation**:

```k
// Inside kboot_orm / kboot_http / kboot_ddd:
const for <FnName, Handler, Meta> in decorated<CommandHandler, namespace kboot_commands> {
    const if Meta.name == TargetCmdName {
        return await Handler(ctx, cmd);
    }
}
```

At LLVM IR generation time, every non-matching `const if` branch ceases to exist—it does not even reach the optimizer as dead code. The remaining call emits a direct static `CALL` instruction with full constant propagation across call boundaries, consuming **0 bytes of runtime reflection tables in `.rodata`** and **0 BTB indirect jump slots**.

---

## 4.2 Zero-Proxy Compile-Time AOP (`wrap { await next() }`)

In `packages/kboot-config/kboot_config.k:1645-1673`, `@Timed`, `@TimedSync`, `@AuditLog`, `@AuditLogSync`, and `@Traced` use K's native `wrap` decorators:

```k
decorator Timed(metric: const u8[:]) on async fn {
    wrap {
        let _timed_t0 = clock_ns();
        defer aop_record_timed(metric, _timed_t0);
        return await next();
    }
}

decorator AuditLog(action: const u8[:]) on async fn {
    wrap {
        let _audit_t0 = clock_ns();
        defer aop_record_audit(action, _audit_t0);
        return await next();
    }
}
```

Stacking `@Timed("billing.tax")` and `@AuditLog("billing.tax")` on an `async fn` weaves both blocks directly into the callee's own function body:
- **Zero proxy object allocation** and **zero interceptor chain dispatch**.
- **Self-invocation safe**: Because the advice lives inside the function's machine code rather than an outer proxy wrapper, calling `compute_tax(...)` from another method in the same module still runs `@Timed` and `@AuditLog`.
- **Cancel-safe**: Because `aop_record_timed` and `aop_record_audit` run inside `defer`, mid-`await` cancellation still records exact latency via monotonic `clock_ns()` (`CLOCK_UPTIME_RAW` / `CLOCK_MONOTONIC` via vDSO — ~15–25 ns with zero kernel trap!).

---

## 4.3 Inside KBoot's Compile-Time `@Injectable` DI Engine

K intentionally omits OOP inheritance, `interface`, `trait`, and runtime vtables. `packages/kboot-config/kboot_config.k:1681-1990` builds type-safe `@Injectable` / `@Inject` / `@Provide` / `@ProvideSync` / `@Override` dependency injection on three compile-time primitives plus one 192-byte atomic slab:

1. **Field-Type Witness Binding**: Iterating `const for <FName, A, FMeta> in decorated<Inject, T>` passes `out.A` into `di_resolve_field(cfg, out.A, FMeta.token, di)`, binding generic parameter `F` to field `A`'s exact concrete type statically.
2. **Zero-Boxing Type Unification (`const if same<Dst, Src>`)**:
   ```k
   fn di_assign_if_same<Dst, Src>(dst: Dst&, val: Src) -> bool {
       const if same<Dst, Src> {
           dst = val;
           return true;
       }
       let _ = dst; let _ = val;
       return false;
   }
   ```
   When scanning `@Override` or `@Provide` factories, mismatched return types compile to `return false;` with zero heap boxing or runtime `TypeId` hashing.
3. **Strict 4-Tier Precedence**:
   - Tier 1: `@Override(token)` in `namespace kboot_overrides` (test/env mocks always win!)
   - Tier 2: `@ProvideSync(token)` in `namespace kboot_providers`
   - Tier 3: `@Provide(token)` async factory in `namespace kboot_providers`
   - Tier 4: Recursive `@Injectable(scope)` struct in `namespace kboot_services`

---

## 4.4 `DiSession` 192-Byte Slab & Hardware-Fast Cycle Detection (`DiGraphResolution.tla`)

Cyclic graphs (`ServiceA -> ServiceB -> ServiceA`) cause unbounded recursion and stack overflow (`SIGSEGV` on the OS stack guard page). `kboot_config::DiSession` (`kboot_config.k:1697-1786`) uses a **192-byte slab (3 contiguous 64-byte cache lines)**:

```
Line 0 [+0..+63]:   [0]=status, [8]=depth, [16]=max_depth_seen, [24]=resolved_count,
                    [32]=overrides_used, [40]=closed, [48]=active_stack[0], [56]=active_stack[1]
Line 1 [+64..+127]: active_stack[2..9]   (63-bit non-zero FNV-1a hashes)
Line 2 [+128..+191]: active_stack[10..15] (max depth = DI_MAX_DEPTH = 16)
```

Before recursing on any token or `@Injectable` struct:
1. `di_key_hash` computes a 63-bit non-zero FNV-1a hash (`offset = 14695981039346656037`, `prime = 1099511628211`, masked with `0x7FFFFFFFFFFFFFFF`).
2. `di_push_key` linearly scans `active_stack[0..depth]` (at most 16 `i64` words across 3 L1d cache lines — < 5 ns). Any match sets `DI_ERR_CYCLE` (`2`) immediately; `depth >= 16` sets `DI_ERR_MAX_DEPTH` (`3`).
3. `defer di_pop_key(di)` clears the slot and decrements `depth` on every exit path.

```k
@ProvideSync("primary_db")
fn kboot_providers::make_db(cfg: const AppCfg&) -> kboot_orm::Db { ... }

@Override("primary_db") // Included only in test builds: preempts production provider
fn kboot_overrides::mock_db(cfg: const AppCfg&) -> kboot_orm::Db { ... }

@Injectable("singleton")
struct kboot_services::OrderRepo {
    @Inject("primary_db") db: kboot_orm::Db = kboot_orm::Db { .. },
}

@Injectable("singleton")
struct kboot_services::OrderService {
    @Inject("primary_db") db: kboot_orm::Db = kboot_orm::Db { .. },
    @Inject("")           repo: kboot_services::OrderRepo = kboot_services::OrderRepo { .. },
}

// Resolve entire graph with cycle/depth/override guarantees:
let svc, ok = await kboot_config::di_wire<kboot_services::OrderService>(cfg);
```

`specs/tla/DiGraphResolution.tla` (272 large states PASS) proves `NoCycleAccepted`, `OverrideTakesPrecedence`, `StackBounded`, and `StackCleanOnDone`.

---

Next: **[Chapter 5 · Stackless Coroutines, `task_scope()` & `using`/`dispose()` Unwind →](ch05-coroutines-task-scope-unwind.md)**
