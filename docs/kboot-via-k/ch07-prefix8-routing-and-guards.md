# Chapter 7 · Prefix8 Single-Instruction Routing & Compile-Time Guard Pipelines

A router sits on the critical path of every HTTP request. Dynamic radix-tree routers (`httprouter`, `matchit`, Spring `PathPatternParser`) walk heap-allocated tree nodes, dereferencing child pointers and testing byte slices segment by segment. KBoot combines **64-bit register Prefix8 SWAR comparison** with **compile-time `const for` devirtualization** to hit **`58.55M ops/s`** across a 20-route API (`1.11x` faster than Rust `matchit 0.8.4`) and **`54.32M ops/s`** on multi-parameter routes (`1.21x` faster than `matchit`).

---

## 7.1 SWAR Prefix8: Comparing 8 Bytes in One CPU Cycle

Modern 64-bit CPUs have 64-bit general-purpose registers (`RAX`/`X0`). Comparing two strings byte-by-byte executes up to 8 loads, 8 compares, and 8 conditional branches—giving the branch predictor 8 opportunities to mispredict.

Instead, packing the first 8 bytes of a route prefix (e.g. `"/v1/orde"`) into a single `u64` integer reduces the initial filter to **one 64-bit load + one `CMP` instruction (1 cycle)**:

```
Route pattern prefix:  "/v1/orde"  ->  u64 immediate constant (compiled directly into instruction!)
Incoming req.path:     "/v1/user"  ->  1x 64-bit load from L1d stack buffer `req.path[0..8]`
CPU execution:         CMP x0, x1  ->  NE -> skip entire route in 1 cycle (0 loop iterations!)
```

Even for routes shorter than 8 bytes, length + packed prefix masks reject > 95% of non-matching routes without ever entering segment splitting or `{param}` extraction.

<!-- KB_LAB:prefix8 -->

---

## 7.2 Three-Pass Compile-Time Dispatch (`dispatch_routes_guarded`)

In `packages/kboot-http/kboot_http.k:5884-5980`, `kboot_http::dispatch_routes_guarded` unrolls every route in `namespace kboot_routes` grouped by HTTP verb and ordered across three specificity passes (`pass = 0` static exact, `pass = 1` parameterized `{id}`, `pass = 2` wildcard `*path`):

```k
async fn dispatch_routes_guarded<Ctx>(
    ctx: const Ctx&, rl: ThrottleLimiter, metrics: MetricsHandle,
    req: Request&, resp: Response&
) -> bool {
    let t0_ns = time_ns();
    metrics_handle_inc_req(metrics);
    let tc = kboot_config::w3c_child_context(req.header("traceparent"));
    var tp_hdr: u8[>..] = [];
    kboot_config::w3c_format_traceparent(tc, tp_hdr);
    let _ = resp.header("traceparent", tp_hdr[..]);
    let _ = resp.header("X-Trace-Id", tc.trace_id[..]);

    for pass in 3 {
        let p_i32 = pass as! i32;
        let rm = req.method[..req.method_len];
        if rm == "GET" || rm == "HEAD" {
            const for <Name, Handler, Meta> in decorated<Get, namespace kboot_routes> {
                if async_match_route_pass("GET", Meta.path, p_i32, req) {
                    const for <TN, TF, TM> in decorated<Throttle, namespace kboot_routes> {
                        const if TN == Name {
                            if !async_check_throttle(rl, metrics, req, resp, Name, TM.max_requests, TM.window_ms) { return true; }
                        }
                    }
                    const for <RN, RF, RM> in decorated<RequireRole, namespace kboot_routes> {
                        const if RN == Name {
                            if !(await run_async_auth_guard(ctx, req, resp, RM.role)) {
                                async_finish_route(metrics, resp, t0_ns); return true;
                            }
                        }
                    }
                    const for <AN, AF, AM> in decorated<RequireAuth, namespace kboot_routes> {
                        const if AN == Name {
                            if !(await run_async_auth_guard(ctx, req, resp, "")) {
                                async_finish_route(metrics, resp, t0_ns); return true;
                            }
                        }
                    }
                    const for <CN, CF, CM> in decorated<CacheControl, namespace kboot_routes> {
                        const if CN == Name { let _ = resp.header("Cache-Control", CM.value); }
                    }
                    const for <DN, DF, DM> in decorated<Deprecated, namespace kboot_routes> {
                        const if DN == Name {
                            let _ = resp.header("Deprecation", "true");
                            let _ = resp.header("X-Deprecated-Reason", DM.reason);
                        }
                    }
                    const for <WN, WF, WM> in decorated<UseMiddleware, namespace kboot_routes> {
                        const if WN == Name {
                            if !(await invoke_named_middleware(ctx, req, resp, WM.name)) {
                                async_finish_route(metrics, resp, t0_ns); return true;
                            }
                        }
                    }
                    await Handler(ctx, req, resp);
                    async_finish_route(metrics, resp, t0_ns);
                    return true;
                }
            }
        }
    }
    return false;
}
```

---

## 7.3 Zero-Alloc Path Parameters & Guard Execution Order

When a parameterized route like `@Get("/v1/orgs/{org_id}/orders/{id}")` matches in pass 1, KBoot copies parameter keys and values directly into `req.param_buf: u8[256]` and stores byte-offset indices in `req.param_k0/k1/v0/v1: i32[8]`—supporting up to 8 path parameters with **zero heap allocation** (`req.param("id")` simply slices `req.param_buf[v0..v1]`).

Every guarded route executes in a fixed, auditable pipeline compiled directly onto that route (and omitted completely on undecorated routes):
1. **W3C `traceparent` + `X-Trace-Id`** (always injected before guards so even `429`/`401` errors carry trace IDs).
2. **`@Throttle`** -> returns `429 Too Many Requests` + `Retry-After` *before* spending CPU on JWT crypto or SQL queries.
3. **`@RequireRole` / `@RequireAuth`** -> executes `@AuthGuard` (`401`/`403`).
4. **`@CacheControl` / `@Deprecated`** -> writes standard RFC headers.
5. **`@UseMiddleware`** -> runs named custom middleware (`@Middleware("name")`).
6. **`Handler`** -> direct static `await Handler(ctx, req, resp)` call followed by latency accounting (`async_finish_route`).

---

Next: **[Chapter 8 · Streaming SSE/Chunked, RFC 1952 Gzip & RFC 9457 `ProblemDetail` →](ch08-streaming-gzip-and-problem-detail.md)**
