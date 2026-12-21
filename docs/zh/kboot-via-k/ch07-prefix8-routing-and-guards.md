# 第 7 章 · Prefix8 单指令路由匹配与编译期守卫管线

路由器位于每一笔 HTTP 请求的必经热路径。动态基数树路由器（`httprouter`、`matchit`、Spring `PathPatternParser`）需要追踪堆上节点指针并逐段切片比对；KBoot 将 **64 位寄存器 Prefix8 单指令比较**与**编译期 `const for` 静态去虚化**结合，在 20 路由 API 表上跑出 **`58.55M ops/s`**（快于 Rust `matchit 0.8.4` 1.11 倍），多参数路由达 **`54.32M ops/s`**（快于 `matchit` 1.21 倍）。

---

## 7.1 SWAR Prefix8：单周期比对 8 字节

64 位 CPU 原生拥有 64 位通用寄存器（`RAX`/`X0`）。逐字节比较两段路径最多需要 8 次加载、8 次比较与 8 次条件分支；而把路由前 8 字节（如 `"/v1/orde"`）打包为单个 `u64` 常量后，粗筛退化为 **1 次 64 位 L1d 加载 + 1 条 `CMP` 指令（1 个时钟周期）**：

```
路由前缀常量： "/v1/orde"  ->  编译期 u64 立即数
入站 req.path："/v1/user"  ->  从栈上 L1d 缓冲 1 次 64 位加载 req.path[0..8]
CPU 执行：     CMP x0, x1  ->  不等，1 周期跳过整条路由（0 次循环！）
```

超过 95% 的不匹配路径在进入分段扫描与 `{param}` 提取前就被单指令淘汰。

<!-- KB_LAB:prefix8 -->

---

## 7.2 三遍特异性编译期展开（`dispatch_routes_guarded`）

在 `packages/kboot-http/kboot_http.k:5884-5980` 中，`kboot_http::dispatch_routes_guarded` 按方法分组并在编译期展开三遍特异性匹配（`pass = 0` 静态精确路径 → `pass = 1` 参数化 `{id}` → `pass = 2` 通配 `*path`）：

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

## 7.3 零分配路径参数与确定性守卫顺序

命中参数化路由（如 `/v1/orgs/{org_id}/orders/{id}`）时，参数键值直接写入栈内联的 `req.param_buf: u8[256]`，偏移记录在 `param_k0/k1/v0/v1: i32[8]`，最多支持 8 个路径参数且**零堆分配**。

每条路由只生成自己携带的装饰器代码（未装饰的 `GET /healthz` 零守卫指令），受保护路由固定按以下顺序执行：
1. **W3C `traceparent` + `X-Trace-Id`**（即使 `429`/`401` 拒绝响应也带完整链路 ID）；
2. **`@Throttle`**（在消耗 CPU 做 JWT 验签或查库前即返回 `429` + `Retry-After`）；
3. **`@RequireRole` / `@RequireAuth`**（调用 `@AuthGuard` 返回 `401`/`403`）；
4. **`@CacheControl` / `@Deprecated`**（写入标准头）；
5. **`@UseMiddleware`**（调用命名中间件）；
6. **`await Handler(ctx, req, resp)`** + `async_finish_route` 延迟结算。

---

下一章：**[第 8 章 · 流式 SSE / Chunked、RFC 1952 Gzip 与 RFC 9457 错误规范 →](ch08-streaming-gzip-and-problem-detail.md)**
