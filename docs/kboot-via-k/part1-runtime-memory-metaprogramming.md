# Part I · Execution Engine, Memory Model & Compile-Time Metaprogramming

> **Chapters 1–4** · How KBoot compiles 13 modular Pure-K packages into a single sub-500 KB native binary with zero garbage collection, zero runtime reflection, compile-time `@Injectable` DI & AOP weaving, and mathematically proved cancellation cleanup.

---

## Chapter 1 · From `.k` Source to Sub-500 KB Native Binary

### 1.1 The Hidden Tax of Runtime-Managed Web Frameworks

In JVM or CLR full-stack frameworks (Spring Boot, ASP.NET Core), starting an HTTP service triggers a five-stage runtime pipeline before the first socket calls `accept()`:

1. **Classloader / Assembly Loading**: Hundreds of JARs/DLLs are unzipped and verified on the heap.
2. **Classpath & Annotation Scanning**: Reflection walks thousands of classes looking for `@RestController`, `@Service`, `@Entity`, `@Transactional`.
3. **Dynamic Proxy Generation**: Bytecode enhancers (CGLIB / ByteBuddy / Castle DynamicProxy) synthesize wrapper subclasses at runtime for AOP aspects (`@Transactional`, `@Timed`) and allocate vtables.
4. **IoC Container Graph Construction**: A runtime `HashMap<Type, Object>` instantiates beans, resolves qualifiers, and wires proxies via reflection.
5. **JIT Warm-up & GC Generational Churn**: Peak throughput arrives only after thousands of warm-up requests and periodic Stop-The-World (STW) GC pauses.

KBoot eliminates **all five runtime stages** by moving discovery, proxy weaving, dependency wiring, schema generation, and route table compilation into **K compiler specialization time**.

### 1.2 Dual Execution Backends: TCC JIT (`k test`) vs Clang/LLVM AOT (`k build`)

Understanding KBoot's two compilation modes prevents subtle portability mistakes:

| Execution Mode | Command | Backend | Latency | Primary Use |
| :--- | :--- | :--- | :--- | :--- |
| **Fast Iteration / Test** | `k test --locked` | Built-in TCC / fast JIT | **50–400 ms** | Unit tests, `TestApp`, `make test-fuzz`, `make test-soak` |
| **Production Native Binary** | `k build -O3 --lto --cpu=native` | Clang + LLVM LTO | **~1–3 s** | Production containers (`~240 KB` macOS ARM64, `~285 KB` Linux ARM64, `~484 KB` Windows x86_64) |

**Engineering Consequence (Why `AGENTS.md` Enforces Value-Struct ABI Discipline)**:
In both TCC JIT and LLVM AOT, small fixed-layout structs (`DomainError`, `ClaimedJob`, `Principal`, `SpecResult`, `Db`) pass cleanly by value across module boundaries with zero heap allocation. Conversely, passing an rvalue struct literal directly into a `const T&` parameter can behave differently across lowering stages—always bind structs to a local `let` before passing by `const T&`:

```k
// Good: explicit local owner works identically under TCC JIT and LLVM AOT
let err = kboot_ddd::err_not_found("order", "ord_99");
let _ = kboot_http::resp_problem_domain_error(resp, req, err);
```

### 1.3 Strict Acyclic 13-Package Layering

KBoot enforces a strict DAG across its 12 submodule packages + 1 umbrella crate (`packages/kboot`), verified automatically by `k audit` and `./build/kboot audit`:

```
Layer 0 (Zero internal deps):  kboot-ddd, kboot-config
Layer 1 (Crypto & Codec):      kboot-auth (ddd), kboot-validation (ddd)
Layer 2 (Transport & Storage): kboot-http (ddd, config, auth, validation),
                               kboot-orm  (ddd, config, auth)
Layer 3 (Runtime Engines):     kboot-realtime, kboot-inertia, kboot-queue,
                               kboot-workflow, kboot-mesh
Layer 4 (Umbrella & CLI):      kboot (composes all 12 + prelude.k), kboot-cli
```

Because there are **zero cyclic package imports** and **zero `.c`/`.h`/`.cpp` files** under `packages/` (`make pure-k-check`), LLVM LTO sees the entire framework + your application as one translation unit and inlines hot decorators, Prefix8 route checks, and `checkfree fn` kernels directly into the caller.

---

## Chapter 2 · Memory Layout Anatomy: Stack, `root struct` Arenas & Atomic Slabs

In *CLR via C#*, the single most important performance chapter distinguishes **value types on the stack** from **reference types on the managed heap**. In KBoot, there is no managed GC heap—instead, every data structure belongs to one of **four deterministic memory archetypes**.

### 2.1 Archetype 1: Fixed-Capacity Stack Structs (`u8[..N]`)

When a struct lives inside an array, crosses an `async fn` boundary, or is copied across `task_scope()` worker tasks, dynamic heap vectors (`u8[>..]`) cannot be trivially copied or borrowed across suspension points. KBoot therefore models domain records with **bounded inline arrays**:

```k
@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)       id: u8[..63] = "",
    @Indexed    @Column("email", "TEXT", false)    email: u8[..127] = "",
    @Column("amount_cents", "INTEGER", false)      amount_cents: i64 = 0,
    @Column("version", "INTEGER", false)           version: i64 = 1,
    @Column("updated_at_ms", "INTEGER", false)     updated_at_ms: i64 = 0,
}
```

- **Zero malloc/free**: Constructing `Order { .. }` reserves one contiguous stack block (~224 bytes).
- **UTF-8 safe truncation**: Helpers like `kboot_ddd::clip(s, 63)` and `kboot_config::clip_utf8(s, 127)` never split a multi-byte UTF-8 rune boundary (`(s[end] & 0xC0) == 0x80`).
- **Cache-line density**: Iterating 100 `Order` structs touches contiguous L1/L2 cache lines with zero pointer chasing.

### 2.2 Archetype 2: `root struct` Arena Containers (`Config`, `UnitOfWork`, `ValidationBag`)

When an application container genuinely holds variable-length data (such as arbitrary `.env` keys/values in `kboot_config::Config`), KBoot uses K's `root struct`—where each dynamic field (`entries: ConfigEntry[>..<]`, `arena: u8[>..]`, `index: i64[>..<]`) is an independent owned storage root bound to the lexical scope of `main()` or a test frame:

```
Config (root struct)
├── entries: ConfigEntry[>..<]   -> [{ key: u8[..127], val_off: i64, val_len: i64 }, ...]
├── arena:   u8[>..]             -> contiguous packed UTF-8 bytes ("KSpace8080true...")
└── index:   i64[>..<]           -> open-addressed power-of-2 hash table (-1 = empty)
```

**Why an Arena instead of `String[]`?**
Instead of allocating one heap block per environment variable, `Config` packs all values into a single `arena: u8[>..]` buffer indexed by `(val_off, val_len)`. When keys are overwritten repeatedly, `config_compact_arena` reclaims dead bytes in O(N), preventing unbounded memory growth during hot config reloads.

### 2.3 Archetype 3: Inline Fast-Path + Overflow Slab (`Request` & `Response`)

Look at the real layout of `kboot_http::Request` (`packages/kboot-http/kboot_http.k:5238-5274`) and `kboot_http::Response` (`kboot_http.k:5276-5295`):

```
struct Request (~4.5 KB stack-resident, 100% borrowable across `await`)
├── method[16] + method_len         (HTTP verb)
├── path[256] + path_len            (URI path)
├── query[256] + query_len          (raw query string)
├── remote_ip[64], auth[256], org_id[64], project_id[64], traceparent[64], mtls_cn[64]
├── param0[128] + param_buf[256] + param_k0/k1/v0/v1[8]  (up to 8 zero-alloc path params)
├── raw_hdrs[1024] + raw_hdrs_len   (header block)
├── body[2048] + body_len           <-- FAST PATH: 0 malloc on 99% of JSON API calls!
└── body_ext_ptr: u64, body_ext_len <-- OVERFLOW PATH: ffi::alloc when body > 2048 B,
                                        deterministically freed by `dispose(req)`!
```

**The Design Insight**:
1. **Why not `u8[>..]` directly on `Request`?** K's async borrow checker requires borrowed inputs across `await` suspension points to have a single stable backing layout. A flat fixed-size struct satisfies that rule statically!
2. **Why `body_ext_ptr` + `dispose()`?** Large uploads (> 2 KB) or large JSON responses (> 3 KB inline in `Response.body[3072]`) seamlessly spill to an explicit `ffi::alloc` buffer, and `using var req = Request { .. };` guarantees `dispose(req)` calls `ffi::free(req.body_ext_ptr)` even if the route handler returns early or is cancelled mid-`await`.

### 2.4 Archetype 4: Lock-Free / Atomic Heap Slabs (`Bulkhead`, `TokenBucket`, `PgAsyncPool`, `DiSession`)

Concurrent handles shared across multiple `task_scope()` tasks or OS threads must be **trivially copyable value handles** wrapping a single `ptr: u64` to an aligned atomic `i64` slab—never shared mutable struct references! Here are four real KBoot slab layouts verified by TLA+:

| Handle Struct | Slab Size | Exact 8-Byte Word Map (`ptr + offset`) | Owner / TLA+ Spec |
| :--- | :---: | :--- | :--- |
| **`Bulkhead`** (`kboot_mesh.k:2042`) | 56 B (7 words) | `[0]=lock, [8]=max_conc, [16]=in_flight, [24]=waiters, [32]=rejected, [40]=closed, [48]=gen` | `AsyncBulkheadIsolation.tla` |
| **`TokenBucket`** (`kboot_mesh.k:2330`) | 64 B (8 words) | `[0]=lock, [8]=cap_milli, [16]=refill_per_sec, [24]=tokens_milli, [32]=last_refill_ms, [40]=consumed, [48]=rejected, [56]=closed` | `TokenBucketLimiter.tla` |
| **`WorkerPoolControl`** (`kboot_queue.k:1136`) | 48 B (6 words) | `[0]=stopping, [8]=in_flight, [16]=claimed, [24]=completed, [32]=failed, [40]=max_concurrency` | `AsyncWorkerPoolDrain.tla` |
| **`DiSession`** (`kboot_config.k:1697`) | 192 B (24 words) | `[0]=status, [8]=depth, [16]=max_depth, [24]=resolved, [32]=overrides, [40]=closed, [48..175]=active_stack[16]` | `DiGraphResolution.tla` |
| **`PgAsyncPool`** (`kboot_orm.k:6402`) | 1,088 B (136 words) | Header `[0..56]` (8 words: `lock, closed, max_conns, active, idle, checkouts, stale_rej, timeouts`) + 32 slots × 4 words (`state, sock, lease_gen, reserved`) | `PgAsyncPool.tla` |

Notice how **every** slab handle implements `fn dispose(h: Handle&)`, so `using var bh = kboot_mesh::bulkhead_open(16);` behaves identically to a stack guard while remaining safe to pass by value into concurrent async tasks.

---

## Chapter 3 · Compile-Time Metaprogramming, AOP Weaving & `@Injectable` DI

### 3.1 How `const for` & `decorated<D, namespace Scope>` Actually Expand

When you write:

```k
@Get("/v1/orders/{id}")
@RequireRole("operator")
@Throttle(60, 60000)
async fn kboot_routes::get_order(ctx: const AppCtx&, req: Request&, resp: Response&) { ... }
```

K does **not** build a runtime hash map of strings or keep metadata tables in `.rodata`. Inside `kboot_http::dispatch_routes_guarded`, the compiler encounters:

```k
const for <FnName, Handler, Meta> in decorated<Get, namespace kboot_routes> {
    if async_match_route("GET", Meta.path, req) {
        // Compile-time check for @RequireRole, @Throttle, @CacheControl on Handler
        await Handler(ctx, req, resp);
        return true;
    }
}
```

At specialization time, the K compiler **unrolls this loop into straight-line `if / else if` machine code**, binding `Meta.path` as a literal constant and calling `kboot_routes::get_order` as a direct static call (eligible for full LLVM inlining!). If you have 20 routes, zero dynamic dispatch occurs.

### 3.2 Zero-Proxy Compile-Time AOP (`wrap { await next() }`)

Spring AOP creates runtime dynamic proxies (CGLIB / JDK Proxy), which fail on `private` or `self`-invoked methods and allocate interceptor chains per call. KBoot uses K's native `wrap` decorators (`packages/kboot-config/kboot_config.k:765-779, 1645-1675`):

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

When you stack `@Timed("billing.compute_tax")` and `@AuditLog("billing.compute_tax")` on an `async fn`, the compiler weaves them directly into the function body:

```k
// Conceptual compile-time expansion (zero proxy object, zero vtable!)
async fn compute_tax(cents: i64) -> i64 {
    let _timed_t0 = clock_ns();
    defer aop_record_timed("billing.compute_tax", _timed_t0);
    {
        let _audit_t0 = clock_ns();
        defer aop_record_audit("billing.compute_tax", _audit_t0);
        return cents / 10;
    }
}
```

Because `defer` runs on **every** exit path—normal return, early error return, or mid-`await` cancellation—your timing and audit telemetry are guaranteed never to drop spans when a downstream call times out.

### 3.3 Inside KBoot's Compile-Time `@Injectable` DI Engine

K language intentionally has **no `interface` keyword, no `trait`, and no runtime vtable** (`k_spec.md` §3.4). How, then, does KBoot provide Angular/NestJS-style `@Injectable` + `@Inject` + `@Provide` + `@Override` dependency injection with zero runtime reflection?

The secret is a three-piece compile-time mechanism in `packages/kboot-config/kboot_config.k:1681-1990`:

1. **Field-Type Witness Binding**: `const for <FName, A, FMeta> in decorated<Inject, T>` passes `out.A` into `di_resolve_field(cfg, out.A, FMeta.token, di)`. That single witness argument binds the generic parameter `F` to the exact concrete type of field `A` at compile time.
2. **Compile-Time Type Equality (`const if same<Dst, Src>`)**: `di_assign_if_same<Dst, Src>(dst, val)` emits `dst = val; return true;` **only** when `Dst` and `Src` are identical types; mismatched providers compile to a dead branch eliminated by LLVM.
3. **Strict Precedence & Active-Stack Cycle Detection (`DiSession`)**:
   - Resolution order for a token: **`@Override` (`kboot_overrides`) → `@ProvideSync` (`kboot_providers`) → `@Provide` async (`kboot_providers`) → nested `@Injectable` (`kboot_services`)**.
   - Before recursing into any token or service, `di_push_key(di, key)` hashes `key` via FNV-1a and scans `active_stack[0..depth]`. If already present, it immediately aborts with `DI_ERR_CYCLE` (`2`) instead of overflowing the call stack. `defer di_pop_key(di)` unwinds the stack cleanly on every exit.

```k
import kboot.prelude;

@ProvideSync("primary_db")
fn kboot_providers::make_db(cfg: const AppCfg&) -> Db { ... }

@Override("primary_db") // Test file only: preempts production provider cleanly!
fn kboot_overrides::mock_db(cfg: const AppCfg&) -> Db { ... }

@Injectable("singleton")
struct kboot_services::OrderRepo {
    @Inject("primary_db") db: Db = Db { .. },
}

@Injectable("singleton")
struct kboot_services::OrderService {
    @Inject("primary_db") db: Db = Db { .. },
    @Inject("")           repo: kboot_services::OrderRepo = kboot_services::OrderRepo { .. },
}

// One-line async graph wiring + JSON introspection manifest
let svc, ok = await kboot_config::di_wire<kboot_services::OrderService>(cfg);
```

**Formal Guarantee (`specs/tla/DiGraphResolution.tla` — 272 large states PASS)**:
- `NoCycleAccepted`: `\A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])`
- `OverrideTakesPrecedence`: `(resolvedViaProd \intersect OverrideKeys) = {}` — a production provider can **never** run when an `@Override` exists for that token.
- `StackCleanOnDone`: `(phase \in {"done", "aborted"}) => (Len(activeStack) = 0)` — zero leaked stack frames after resolution or abort.

---

## Chapter 4 · Async-First Coroutines, `task_scope()` & `using`/`dispose()` Unwind

### 4.1 Cooperative `task_scope()` Driving (Why Naive Event Loops Stall)

In `packages/kboot/kboot.k:747-785`, `serve_concurrent_loop` runs accepted HTTP/1.1 connections over K's structured-concurrency `task_scope()`:

```k
task_scope() { scope =>
    loop {
        if kboot_http::async_server_is_draining(srv) || is_cancelled() {
            kboot_http::async_server_begin_drain(srv);
            break;
        }
        let want_accept = scope.active() == 0 || (lfd > 0 && net::poll_read(lfd, 0) == 1);
        if want_accept {
            let peer = kboot_http::async_server_accept_lease_async(srv, accept_poll_ms).join();
            if kboot_http::async_peer_valid(peer) {
                let _ = scope.spawn(serve_peer_task(peer, app, db, ctx, rl, metrics), max_concurrency);
            }
        }
        var steps: i64 = 0;
        while scope.active() > 0 && steps < 8 {
            let _ = scope.step();
            steps += 1;
        }
        if scope.active() > 0 { let _ = scope.wait_for(1); }
    }
    scope.join_all();
}
```

**Why is `want_accept` guarded by `scope.active() == 0 || net::poll_read(lfd, 0) == 1`?**
- If the loop unconditionally parked on `accept(accept_poll_ms = 50)` while `scope.active() > 0`, every in-flight Keep-Alive peer would wait up to 50 ms between coroutine steps!
- Conversely, if it never called `scope.step()` / `scope.wait_for(1)` inside the loop, spawned tasks wouldn't progress until `scope.join_all()` at shutdown!
- By checking `poll_read(lfd, 0) == 1` when active tasks exist and stepping up to 8 ready tasks per tick before `wait_for(1)`, KBoot achieves sub-millisecond response latency under concurrent load with zero OS thread-per-connection overhead.

### 4.2 Deterministic LIFO Unwind Under Mid-`await` Cancellation

Consider a handler that holds an outer TCP socket (`using var sock = ...`) and an inner database transaction (`using var tx = kboot_orm::tx_guard_begin(db)`), then awaits an upstream RPC that gets cancelled by `tasks::timeout`:

```
Acquire order:   [1] outer TcpSocket   -->  [2] inner TxGuard (BEGIN)
Cancel fires mid-await!
Unwind order:    [2] dispose(tx)  --> ROLLBACK uncommitted writes FIRST
                 [1] dispose(sock)--> close(fd) SECOND (strict LIFO)
```

`specs/tla/AsyncTaskCancelDispose.tla` exhaustively proves four invariants across every cancellation point:
1. **Zero resource leaks** on terminal states (`sockOpen == FALSE /\ txOpen == FALSE`).
2. **Idempotent at-most-once disposal** (`disposeCount <= 1` per resource).
3. **Cancellation always rolls back uncommitted transactions** (`cancelled => ~txCommitted`).
4. **Strict LIFO ordering**: inner transaction unwinds strictly before outer socket teardown.

### 4.3 Declarative Startup & Graceful Shutdown Fencing (`GracefulLifecycle.tla`)

`kboot::serve_app` enforces a strict state-machine barrier around `@OnStart` / `@OnShutdown` hooks (`namespace kboot_lifecycle`):

```
init ──(@OnStart ok)──▶ started ──(open listener)──▶ serving ──(SIGTERM/drain)──▶ draining
 │                                                                                  │
 └─(@OnStart fail)──▶ aborted (listener NEVER opens!)        (activeConns == 0)─────┘
                                                                                    ▼
                                                            close listener ─▶ @OnShutdown ─▶ stopped
```

`specs/tla/GracefulLifecycle.tla` proves `ListenRequiresStartupOk` (no traffic ever reaches a half-initialized app) and `ShutdownHooksAfterDrain` (`@OnShutdown` never closes DB pools or flushes telemetry while an in-flight HTTP request is still executing).

### 4.4 Part I Anti-Patterns & Diagnostic Checklist

| Anti-Pattern | Failure Mode | KBoot First-Principle Remedy |
| :--- | :--- | :--- |
| Passing rvalue struct directly to `const T&` | Subtle codegen divergence across TCC JIT / AOT | Bind to `let x = ...;` before passing to `const T&` |
| Putting `u8[>..]` fields on structs passed to `scope.spawn` | Async borrow checker rejects non-stable owner | Use fixed-cap `u8[..N]` or atomic slab handle (`ptr: u64`) |
| Inserting artificial `yield_now()` boilerplates in `async fn` | Unnecessary coroutine state-machine split (`kboot audit` flags it) | Only `await` real I/O or cooperative timers |
| Using `return` inside `db.transaction() { ... }` trailing block | Early return bypasses trailing `DomainError` commit/rollback handoff | Prefer `using var tx = kboot_orm::tx_guard_begin(db);` + explicit `tx_guard_commit(tx)` |

---

Next: **[Part II · Network Reactor, Wire Protocols & Pure-K Cryptography →](part2-network-protocols-security.md)**
