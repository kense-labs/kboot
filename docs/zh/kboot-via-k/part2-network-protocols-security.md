# 第二卷 · 网络 Reactor、线协议栈与纯 K 密码学内核

第一卷剖析了进程内部的内存模型、编译期元编程与异步取消展开。本卷沿着单个 HTTP 请求从 TCP 套接字进入应用处理器再写回网络字节流的完整生命周期，逐层拆解每一个字节边界：编译期三遍路由派发、HTTP/1.1 Keep-Alive 流水线与排空、SSE/Chunked 流式传输、RFC 1952 Gzip 与防炸弹解压、RFC 9457 `ProblemDetail`、128 字节 LUT 校验、常量时间密码学、加固 JWT、Argon2id、TOTP 防重放以及 JWKS / TLS 1.3 热轮换。

---

## 第 5 章 · Prefix8 静态路由、编译期守卫链与 512 并发 Keep-Alive Reactor

### 5.1 三遍编译期路由展开（`dispatch_routes_guarded`）

传统框架（Express、Spring MVC、Actix）在启动期动态构建堆上基数树，并将中间件闭包存入动态数组；请求到来时逐级指针跳转匹配并依次装箱调用中间件。

`kboot_http::dispatch_routes_guarded`（`packages/kboot-http/kboot_http.k:5884`）在编译期通过 `const for` 按 HTTP 方法分组展开，并按三遍特异性顺序匹配（`pass = 0` 静态精确路径 → `pass = 1` 参数化路径 `{id}` → `pass = 2` 通配路径 `*path`）：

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
                                async_finish_route(metrics, resp, t0_ns);
                                return true;
                            }
                        }
                    }
                    const for <AN, AF, AM> in decorated<RequireAuth, namespace kboot_routes> {
                        const if AN == Name {
                            if !(await run_async_auth_guard(ctx, req, resp, "")) {
                                async_finish_route(metrics, resp, t0_ns);
                                return true;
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
                                async_finish_route(metrics, resp, t0_ns);
                                return true;
                            }
                        }
                    }
                    await Handler(ctx, req, resp);
                    async_finish_route(metrics, resp, t0_ns);
                    return true;
                }
            }
        }
        // POST / PUT / PATCH / DELETE 分支结构完全一致
    }
    return false;
}
```

这一编译期展开直接带来四项确定性工程性质：
1. **声明顺序无关**：由于 `pass = 0` 会先完整扫描所有静态路径，即使把 `@Get("/v1/orders/{id}")` 写在 `@Get("/v1/orders/export")` 之前，也绝不会发生参数路由遮蔽静态路由的隐蔽故障。
2. **未装饰路由零中间件税**：`const if TN == Name` 在编译期求值，公开的 `GET /healthz` 不会生成任何限流查询、鉴权守卫或中间件分支指令。
3. **固定可审计的守卫顺序**：每条受保护路由严格按 `W3C traceparent 透传 -> @Throttle (429) -> @RequireRole / @RequireAuth (401/403) -> @CacheControl / @Deprecated 响应头 -> @UseMiddleware -> Handler -> 指标/延迟收口` 执行。恶意高频请求在触发 JWT 验签、密码学哈希或数据库查询之前就被 `429` 拦截。
4. **Prefix8 快速拒斥（`80.13M ops/s`）**：静态前缀比较将前 8 字节打包为单个 `u64` 整数单指令比对，绝大多数不匹配路径在进入逐段扫描前即被淘汰。

### 5.2 支持流水线的 Keep-Alive 帧解析（`read_request_async_ka`）

HTTP/1.1 Keep-Alive 允许客户端在单条 TCP 连接上连续或流水线发送数百个请求。朴素实现每次新建缓冲区并丢弃超过 `Content-Length` 的剩余字节，会直接截断并损坏紧随其后的流水线请求。

`kboot_http::read_request_async_ka`（`kboot_http.k:6768-6807`）为每条连接维护持久的 `carry: u8[>..]` 滑动缓冲：

```k
async fn read_request_async_ka(
    sock: i64, timeout_ms: i32, carry: u8[>..]&,
    req: Request&, keep_alive_out: bool&
) -> i32 {
    keep_alive_out = false;
    var hdr_end: i64 = -1;
    loop {
        let rel = find(carry[..], "\r\n\r\n");
        if rel >= 0 { hdr_end = rel; break; }
        if carry.len > 65536 { carry.clear(); return -1; }   // 64 KiB 请求头硬上限
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { return if carry.len == 0 && n == 0 { 0 } else { -1 }; }
    }
    var cl: i64 = 0;
    if !http_parse_raw_into_async_req_ka(carry[..], hdr_end, req, cl, keep_alive_out) {
        carry.clear();
        return -1;
    }
    if cl < 0 || cl > 4194304 { carry.clear(); return -1; }  // 4 MiB 请求体硬上限
    req.sock = sock;
    let body_start = hdr_end + 4;
    let total_need = body_start + cl;
    while carry.len < total_need {
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { carry.clear(); return -1; }
    }
    if cl > 0 { req_set_body(req, carry[body_start..total_need]); }
    // 完整保留粘包/流水线中下一条请求的已到达字节
    if carry.len > total_need {
        var rem: u8[>..] = [];
        rem.append(carry[total_need..]);
        carry.clear();
        carry.append(rem[..]);
    } else {
        carry.clear();
    }
    return 1;
}
```

这 40 行代码内嵌了四道防线：
- **防 Slowloris 与超大头攻击**：若 `65,536` 字节（`64 KiB`）内或 `timeout_ms` 超时前仍未收到 `\r\n\r\n`，立即断开连接；
- **精确区分正常空闲关闭与半包异常断开**：只有 `carry.len == 0 && n == 0` 才返回 `0`（两笔请求之间的干净 EOF）；报文读到一半对端断开则一律返回 `-1`；
- **防 HTTP 请求走私（Request Smuggling）**：`http_parse_raw_into_async_req_ka` 拒绝同时携带 `Transfer-Encoding` 与 `Content-Length`、拒绝值不一致的重复 `Content-Length`，并在分配 `body_ext_ptr` 之前拦截负值或超过 `4 MiB` 的长度；
- **`HEAD` 响应体抑制**：`write_response_async_ka` 通过 `suppress_body` 在保持 `Content-Length` 精确一致的同时不写出响应体字节（RFC 9110 §9.3.2）。

### 5.3 Keep-Alive 优雅排空（`AsyncKeepAliveDrain.tla` & `AsyncServerShutdownDrain.tla`）

滚动发布收到 `SIGTERM` 时，直接强杀套接字会打断正在执行的 `POST /v1/payments` 引发重试重复扣款；而不给 Keep-Alive 连接发送关闭信号，客户端又会源源不断复用长连接导致 Pod 拖到 `SIGKILL`。

`kboot_http::AsyncServerHandle`（`kboot_http.k:6587`）在原子 Slab 中维护 `draining` 与 `active_conns`：
1. `kboot_http::async_server_begin_drain(srv)` 原子置位 `draining = 1`，停止接受新连接；
2. 每个连接协程在第 `k` 与第 `k+1` 笔请求边界检查 `draining`：已在途的请求正常执行完毕，响应头自动改写为 `Connection: close\r\n` 而非 `keep-alive`，随后退出循环并通过 `AsyncPeerLease.dispose()` 递减 `active_conns`；
3. `task_scope()` 的 `scope.join_all()` 阻塞至 `active_conns == 0` 后，才关闭监听套接字并按逆序执行 `@OnShutdown`。

`AsyncKeepAliveDrain.tla` 穷举证明 `NoPostDrainRequestStarted`、`InFlightCompletesWithClose` 与 `ZeroActiveOnShutdown`。

---

## 第 6 章 · 流式协议、RFC 1952 Gzip 与 RFC 9457 `ProblemDetail`

### 6.1 非阻塞 SSE（`AsyncSseStream`）与分块流（`AsyncChunkedStream`）

大模型逐 Token 输出、实时构建日志推送无法先在内存中拼完整个响应体再写出。KBoot 提供两个由 `using` 托管的异步流原语（`kboot_http.k:6883-6995`）：

```k
@Get("/v1/agent/stream")
async fn kboot_routes::stream_tokens(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let origin = req.header("Origin");
    using var sse = await kboot_http::sse_begin_async(req.sock, origin, "https://app.example.com");
    if !sse.open { return; }
    resp.streamed = true;   // 通知 Reactor 跳过常规缓冲响应写出，防止同一套接字双写！

    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"你好\"}", "evt-1");
    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"世界\"}", "evt-2");
    let _ = await kboot_http::sse_send_async(sse, "done", "{}", "evt-3");
}
```

协议层面的细节防护：
- **穿透反向代理缓冲**：`sse_begin_async` 自动发送 `Cache-Control: no-cache, no-transform`、`Connection: close` 与 `X-Accel-Buffering: no`，避免 Nginx/Envoy 攒满 4 KB 才吐出第一批 Token；
- **防响应头 CRLF 注入**：回写 `Access-Control-Allow-Origin` 前强检 `!has_ctl_header_char(origin)` 与白名单精确匹配；
- **防 SSE 事件帧注入**：`sse_send_async` 将 `data` 中的 `\r`/`\n` 自动拆分为多行 `data: <line>\n`，防止用户输入包含 `\n\nevent: admin\ndata: ...` 伪造服务端事件；
- **HTTP/1.1 分块流（`AsyncChunkedStream`）**：`chunked_begin_async` 写出 `Transfer-Encoding: chunked\r\n\r\n`，每次 `chunked_write_async` 写出 `<hex-len>\r\n<payload>\r\n`，结束时 `chunked_finish_async` 写出终止帧 `0\r\n\r\n`。

### 6.2 纯 K RFC 1952 Gzip 与防 Zip-Bomb 解压上限

`kboot_http::resp_compress_gzip`（`kboot_http.k:6849-6870`）在压缩前依次校验六条规则：

| 检查项 | `resp_compress_gzip` 实际规则 | 工程原因 |
| :--- | :--- | :--- |
| 1. 客户端协商 | `req_accepts_gzip(req)`：要求含 `gzip` 且拒收 `gzip;q=0` / `gzip;q=0.0`（放行 `q=0.1..0.9`） | 遵循 RFC 9110 §12.5.3 |
| 2. 状态码过滤 | 跳过 `1xx`、`204`、`304` | 无体响应禁止附带 `Content-Encoding` |
| 3. MIME 白名单 | 仅压缩 `application/json`、`text/*`、`application/javascript`、`application/xml`、`image/svg+xml` | 避免对 PNG/JPEG/WOFF2/MP4 空耗 CPU |
| 4. 防二次压缩 | 若响应头已含 `Content-Encoding:` 则直接跳过 | 防止预压缩静态资源被双重打包 |
| 5. 体积阈值 | `plen < min_bytes`（默认 `512` 字节）不压缩 | 极小负载压缩收益低于头开销 |
| 6. 防负压缩 | 仅当 `gz.len < plen` 时替换响应体 | 绝不写出比明文更大的压缩结果 |

压缩生效后同时追加 `Content-Encoding: gzip` 与 `Vary: Accept-Encoding`（防止 CDN 将压缩字节错误缓存给不支持 gzip 的旧客户端）。入站解压函数 `kboot_http::gzip_decompress_safe(src, max_output, out)`（`kboot_http.k:6873`）内置 **16 MiB（`16,777,216` 字节）硬上限**（`max_output <= 0` 时默认 `1 MiB`），10 KB 的全零 Gzip 炸弹会在触顶瞬间中止，绝不打爆进程 RSS。

### 6.3 机器可读错误规范：RFC 9457 `ProblemDetail`

`kboot_http::resp_problem`（`kboot_http.k:7066`）与 `kboot_http::resp_problem_domain_error`（`kboot_http.k:7101`）统一输出符合 RFC 9457 的 `Content-Type: application/problem+json`：

```json
{
  "type": "https://kboot.dev/problems/validation_failed",
  "title": "Validation Failed",
  "status": 422,
  "detail": "2 field(s) failed validation",
  "instance": "/v1/orders",
  "traceId": "4bf92f3577b34da6a3ce929d0e0e4736",
  "errors": [
    { "field": "customerEmail", "code": "email", "message": "must be a valid email address" },
    { "field": "amountCents",   "code": "range", "message": "must be between 1 and 100000000" }
  ]
}
```

所有 `DomainError` 类型确定性映射至标准状态码（`422`/`401`/`403`/`404`/`409`/`429`/`503`），并自动附带 `traceId` 关联后端 OTLP Span 与脱敏日志。

---

## 第 7 章 · 零正则 128B LUT 校验、三态 `Patch<T>` 与 `fields<T>` 编解码

### 7.1 为什么入参校验坚决不用回溯正则

回溯型正则引擎（PCRE / ECMAScript）在恶意构造的 60 字节字符串下即可触发指数级回溯（ReDoS），瞬间打满工作线程。

`kboot-validation` 采用 128 字节静态 ASCII 位掩码查找表（`VAL_ASCII_MASK: u8[128]`，`packages/kboot-validation/kboot_validation.k:265-274`）搭配 `checkfree fn` 单遍有限自动机：

```k
// bit0 (1) = slug (a-z0-9)
// bit1 (2) = alphanum (a-zA-Z0-9)
// bit2 (4) = email_local_extra (. _ - + %)
// bit3 (8) = hex (0-9a-fA-F)
let VAL_ASCII_MASK: u8[128] = [ ... ];

checkfree fn is_valid_email_trimmed(s: const u8[:]) -> bool {
    let n = s.len;
    guard n >= 3 && n <= 254 else { return false; }
    var at: i64 = -1;
    var dot_after_at = false;
    var prev_dot = false;
    var label_len: i64 = 0;
    var label_has_alpha = false;
    for i in 0..n {
        let c = s[i];
        guard c > 32 && c < 127 else { return false; }  // 静态证明 c 落在 33..126！
        if c == '@' {
            if at >= 0 || i == 0 || i == n - 1 || i > 64 || prev_dot { return false; }
            at = i; prev_dot = false; label_len = 0; label_has_alpha = false;
            continue;
        }
        let m = VAL_ASCII_MASK[c as i64];               // 编译器证明零越界检查
        if at < 0 {
            if (m & 6) == 0 { return false; }           // bit1 | bit2
            if c == '.' {
                if i == 0 || prev_dot { return false; } // 拦截首字符 '.' 与连续 '..'
                prev_dot = true;
            } else { prev_dot = false; }
        } else {
            // 域名标签：<= 63 字节，禁止首尾 '-'，TLD >= 2 字符且含字母
            ...
        }
    }
    return at > 0 && dot_after_at && label_len >= 2 && label_has_alpha && (n - at - 1) <= 253;
}
```

`guard c > 32 && c < 127` 让编译器在编译期消除了 `VAL_ASCII_MASK[c as i64]` 的数组越界检查，单字符分类仅需 **1 次 L1 缓存读取 + 1 次按位与**，吞吐达 **`32.11M ops/s`**，最坏时间复杂度严格 O(N)、零堆分配。

### 7.2 三态 `Patch<T>` 解决局部更新语义丢失

处理 `PATCH /v1/users/{id}` 时，一个可空字段存在三种完全不同的客户端意图：
1. **未传递该键**（`{"email": "a@b.com"}`）→ 保持数据库原值不变；
2. **显式传 `null`**（`{"nickname": null}`）→ 将数据库列清空为 `NULL`；
3. **传入新值**（`{"nickname": "roy"}`）→ 校验并更新为 `"roy"`。

二态 `Option<T>` 会把 (1) 和 (2) 混为一谈。`kboot_validation::Patch<T>`（`kboot_validation.k:32`）用代数类型明确区分三态：

```k
enum Patch<T> {
    Missing,    // JSON 未出现该键 -> 不更新该列
    Null,       // JSON 显式为 null -> 置为 SQL NULL
    Value(T),   // JSON 传入有效值 -> 校验并更新
}
```

### 7.3 零宏 `fields<T>` 编解码与 `@PublicUrl` / `@Sensitive` 防护

`kboot_http::bind_and_validate(req, resp, dst)` 在单次 `const for` 遍历 `fields<T>` 中完成 JSON/表单解码、camelCase `@JsonName` 映射与全部规则校验，将同一请求中的所有字段错误一次性收集进 `ValidationBag` 返回 `422`：
- **`@PublicUrl` 防 SSRF**：拦截 `localhost`、`127.0.0.0/8`、`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`169.254.169.254`（云元数据地址）、`::1`、`fc00::/7`、IPv4 映射 IPv6（`::ffff:127.0.0.1`）以及纯十进制整数 IP（`http://2130706433`）；
- **`@Sensitive` 自动脱敏**：标记 `@Sensitive` 的字段在 `to_json_redacted` 与结构化日志输出时自动替换为 `"[REDACTED]"`，避免密码、API Key 或 Webhook 密钥泄漏至日志系统。

---

## 第 8 章 · 常量时间密码学、加固 JWT、Argon2id 与 TOTP MFA

### 8.1 编译器证明的常量时间比较（`checkfree fn ct_eq`）

普通 `a == b` 在第一个不同字节处提前返回，攻击者在低抖动内网中通过统计大量请求的纳秒延迟即可逐字节还原 HMAC 签名。

```k
// packages/kboot-auth/kboot_auth.k:20-27
checkfree fn ct_eq(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    var diff: u8 = 0;
    for i in 0..a.len {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}
```

`checkfree fn` 让编译器强制证明循环体内零越界分支、零早退，所有 HMAC 标签、API Key SHA-256 哈希、CSRF Token、密码摘要、TOTP 验证码与 SCRAM-SHA-256 服务端签名比对均严格恒定时间。

### 8.2 64 槽 HMAC Midstate 缓存（`766.6K ops/s` JWT 签验）

按 RFC 2104，`HMAC-SHA256(K, msg) = SHA256((K' ^ opad) || SHA256((K' ^ ipad) || msg))`。对于约 180 字节的典型 JWT 载荷，每次重复压缩 `K' ^ ipad` 与 `K' ^ opad` 两块 64 字节首块要耗掉约 40% 的 SHA-256 压缩轮次。

`kboot_auth::hmac_sha256_cached_ctx`（`kboot_auth.k:306`）在线程安全的 64 槽表中缓存预计算好的 32 字节 `(ipad_state, opad_state)` 中态，热路径只需拷贝 32 字节中态即可直接压缩消息体；密钥轮换或吊销时调用 `kboot_auth::hmac_cache_evict(old_key)` 立刻擦除旧中态。

### 8.3 加固 JWT 验签（`jwt_verify_hs256_strict`）

真实生产中大量 JWT 漏洞发生在**验签通过之后的声明解析阶段**。`kboot_auth::jwt_verify_hs256_strict`（`kboot_auth.k:622-688`）逐条封堵常见绕过手法：

```k
json::each_member(pr) { key =>
    if find(key, "\\") >= 0 {
        claim_bad = true;                                    // 1. 拒绝反斜杠转义键（如 "\u0065xp"）
        json::skip(pr);
    } else if key == "exp" {
        if has_exp { claim_bad = true; }                     // 2. 拒绝重复 "exp" 走私
        exp_val = json::read_int(pr);
        has_exp = true;
    } else if key == "nbf" {
        if has_nbf { claim_bad = true; }                     // 3. 拒绝重复 "nbf"
        nbf_val = json::read_int(pr);
        has_nbf = true;
    } ...
}
let lw = clamp(leeway_sec, 0, 86400);                        // 4. 时钟容差硬限 0..86400s
let expired = !has_exp || (now_sec - lw >= exp_val);         // 5. 强制要求 exp，拒绝永不过期令牌
let not_yet = has_nbf && nbf_val > (kboot_ddd::I64_MIN_VAL + lw)
                      && (now_sec < nbf_val - lw);           // 6. 防止极端 nbf 下溢绕过！
```

| 攻击类型 | 朴素实现缺陷 | `jwt_verify_hs256_strict` 防护 |
| :--- | :--- | :--- |
| **算法混淆** | 接受 `alg: "none"` 或用公钥当 `HS256` 密钥验签 | 严格绑定密钥算法（`HS256` / `ES256` / `EdDSA` 互不串用） |
| **重复键走私** | `{"exp": 1000, "exp": 9999999999}` 前后解析器取不同值 | 出现重复 `exp`/`nbf`/`iss`/`aud` 直接判 `claim_bad = true` |
| **Unicode 转义键绕过** | `{"\u0065xp": 1000}` 绕过原始字符串匹配 | 任何包含 `\` 的声明键一律拒收 |
| **`nbf` 整数下溢** | 构造 `nbf = -9223372036854775808` 使 `nbf - lw` 回绕 | 减法前校验 `nbf_val > I64_MIN_VAL + lw` |
| **缺失 `exp`** | 缺省放行导致永久有效令牌 | `!has_exp` 直接判定过期 |

### 8.4 OWASP #1 Argon2id PHC 与零停机透明升级

`kboot_auth::password_hash_argon2id`（`kboot_auth.k:1974`）采用纯 K RFC 9106 Argon2id 与 16 字节 OS CSPRNG 盐（默认 OWASP 推荐参数：`mem_kib = 19456` / 19 MiB、`iterations = 2`、`parallelism = 1`、`tag_len = 32`），生成标准 PHC 串：

```
$argon2id$v=19$m=19456,t=2,p=1$<base64-salt>$<base64-32B-hash>
```

存量 PBKDF2 用户表无感平滑迁移只需 6 行登录逻辑：

```k
if !kboot_auth::password_verify_auto(input.password[..], user.password_hash[..]) {
    return kboot_ddd::err_unauthorized("invalid_credentials", "invalid email or password");
}
if kboot_auth::password_needs_rehash(user.password_hash[..]) {
    var upgraded: u8[>..] = [];
    if kboot_auth::password_hash_argon2id(input.password[..], upgraded) {
        let _ = update_user_password_hash(tx.db, user.id[..], upgraded[..]);
    }
}
```

`password_verify_auto` 自动分流 `$argon2*` 与 `pbkdf2_sha256$`，遇到未知前缀（如明文或 MD5）直接 Fail-Closed 返回 `false`。

### 8.5 RFC 6238 TOTP 防重放围栏（`TotpReplayGuard.tla`）与一次性恢复码

普通 RFC 6238 校验放行 `[base_step - skew, base_step + skew]` 窗口内全部时间步（`period = 30s, skew = 1` 时有效期长达 90 秒），钓鱼中间人截获 6 位动态码后数秒内即可重放登录第二会话。

`kboot_auth::totp_verify_fenced`（`kboot_auth.k:2056-2085`）在保留时钟容差的同时根治同窗重放：

```k
let base_step = unix_sec / period;
var matched_step: i64 = -1;
var delta = -skew;
while delta <= skew {
    let s = base_step + delta;
    if s >= 0 && s > last_used_step {             // 严格单调时间步围栏
        let expected = otp::hotp(secret_raw, s as u64, digits, otp::ALGO_SHA1);
        if expected >= 0 {
            var exp_buf: u8[>..] = [];
            otp::format_code(expected, digits, exp_buf);
            if ct_eq(exp_buf[..], code) && matched_step < 0 {
                matched_step = s;
            }
        }
    }
    delta += 1;
}
if matched_step > last_used_step {
    last_used_step = matched_step;                // 配合条件 SQL 原子落库
    return true;
}
return false;
```

两个关键细节：即使在 `delta = -1` 已命中，循环仍会扫完剩余时间步（避免暴露命中偏移的时序侧信道）；落库时配合 `UPDATE mfa_devices SET last_used_step = ? WHERE user_id = ? AND last_used_step < ?`，可防止同一 6 位码并发双登录。

设备遗失恢复码由 `kboot_auth::recovery_codes_generate`（`kboot_auth.k:2089`）从 32 字符无歧义字母表（去除 `0/O/1/I`）生成 `XXXX-XXXX` 明文（仅展示一次），数据库仅落盘 SHA-256 摘要；`kboot_auth::recovery_code_consume` 常量时间遍历并置位 `used_mask: u64`（`TotpReplayGuard.tla` 736 态 PASS）。

### 8.6 多算法 OIDC JWKS（`JwksKeyRotation.tla`）与双缓冲 TLS 1.3（`TlsCertRotation.tla`）

- **粘性 JWKS 吊销墓碑**：`kboot_auth::JwksKeyRing`（`kboot_auth.k:1569`）为每把公钥绑定 `alg`（`ES256` 或 `EdDSA`）与粘性 `revoked: bool` 墓碑。即便定时拉取命中有缓存延迟的 CDN 边缘节点，`jwks_refresh_json` 也会保留墓碑，绝不复活已吊销 `kid`。
- **无撕裂 TLS 1.3 热轮换**：`TlsCertStore` 维护两套证书/私钥槽位（`slot 0`、`slot 1`）与原子活动索引。轮换证书时先在非活动槽解析 PEM 并核验公私钥配对，全部合法后才原子切换活动槽索引——即便 certbot 写入半截坏文件，线上握手依然零中断。

### 8.7 第二卷反模式与排障清单

| 反模式 | 故障表现 | KBoot 正解 |
| :--- | :--- | :--- |
| `sse_begin_async` 后继续调用 `resp.json(...)` | 同一套接字被写入第二份 HTTP 响应头，破坏事件流 | `sse_begin_async` 成功后立即置 `resp.streamed = true;` |
| 手动 Gzip 却漏写 `Vary: Accept-Encoding` | CDN 把压缩响应错误返回给不支持 gzip 的客户端 | 使用 `kboot_http::resp_compress_gzip` 自动成对写入两项头 |
| 用二态 `Option<T>` 接收 `PATCH` 请求 | 未传字段被误判为 `null`，覆盖清空数据库原值 | 局部更新 DTO 使用 `kboot_validation::Patch<T>` |
| 仅内存推进 `last_used_step` 未做 SQL CAS | 两条并发请求携同一 6 位 TOTP 码同时通过校验 | 落库条件带 `WHERE user_id = ? AND last_used_step < ?` |
| 刷新 JWKS 时整表清空重建 | 陈旧 CDN 快照复活已吊销的泄露公钥 | 使用 `kboot_auth::JwksKeyRing` 粘性墓碑机制 |

---

下一卷：**[第三卷 · 战略 DDD、CQRS 总线与双引擎持久化 →](part3-ddd-persistence-engine.md)**
