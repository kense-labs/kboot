# Part II · Network Reactor, Wire Protocols & Pure-K Cryptography

Part I showed how KBoot eliminates heap churn and reflection inside a process. Part II follows a single HTTP request from the TCP socket to the application handler and back onto the wire, inspecting every byte boundary: compile-time route dispatch, Keep-Alive pipelining, RFC 1952 Gzip and streaming SSE/Chunked framing, RFC 9457 error serialization, 128-byte LUT validation, constant-time cryptography, and multi-algorithm JWKS / TLS 1.3 rotation.

---

## Chapter 5 · Prefix8 Routing, Compile-Time Guards & the 512-Peer Keep-Alive Reactor

### 5.1 Three-Pass Compile-Time Route Dispatch (`dispatch_routes_guarded`)

In runtime-registered frameworks (Express, Spring MVC, Actix), route registration constructs a heap-allocated radix tree at startup and stores middleware closures in dynamic vectors. When a request arrives, the server walks pointer-chasing nodes and invokes boxed middleware closures one by one.

`kboot_http::dispatch_routes_guarded` (`packages/kboot-http/kboot_http.k:5884`) replaces that entire runtime graph with a compile-time `const for` expansion grouped by HTTP method and ordered by three specificity passes (`pass = 0` static, `pass = 1` parameterized `{id}`, `pass = 2` wildcard `*path`):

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
        // POST / PUT / PATCH / DELETE branches follow identically
    }
    return false;
}
```

Four mechanical properties emerge directly from this expansion:
1. **Declaration-order independence**: Because pass `0` checks every static route before pass `1` checks any `{param}` route, declaring `@Get("/v1/orders/{id}")` above `@Get("/v1/orders/export")` never shadows `/v1/orders/export`.
2. **Zero middleware tax on undecorated routes**: `const if TN == Name` evaluates at compile time. A public `GET /healthz` handler compiles down to a direct call with **zero** rate-limiter lookup, **zero** auth check, and **zero** middleware dispatch instructions.
3. **Deterministic guard order**: Every guarded route executes in a fixed, auditable sequence: `W3C traceparent -> @Throttle (429) -> @RequireRole / @RequireAuth (401/403) -> @CacheControl / @Deprecated headers -> @UseMiddleware -> Handler -> metrics/latency finish`. A rate-limited attacker is rejected with `429` before spending CPU on PBKDF2, JWT signature verification, or database queries.
4. **Prefix8 fast rejection (`80.13M ops/s`)**: For static prefix checks, the route matcher compares the first 8 bytes packed into a single `u64` integer before entering any segment loop, discarding mismatched paths in one CPU instruction.

### 5.2 Pipelined Keep-Alive Framing (`read_request_async_ka`)

HTTP/1.1 Keep-Alive lets a client reuse one TCP connection for hundreds of sequential or pipelined requests. Naive parsers read into a fresh buffer per request and discard bytes past `Content-Length`, silently corrupting pipelined requests.

`kboot_http::read_request_async_ka` (`kboot_http.k:6768-6807`) maintains a persistent per-connection `carry: u8[>..]` buffer across requests:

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
        if carry.len > 65536 { carry.clear(); return -1; }   // Hard 64 KiB header cap
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { return if carry.len == 0 && n == 0 { 0 } else { -1 }; }
    }
    var cl: i64 = 0;
    if !http_parse_raw_into_async_req_ka(carry[..], hdr_end, req, cl, keep_alive_out) {
        carry.clear();
        return -1;
    }
    if cl < 0 || cl > 4194304 { carry.clear(); return -1; }  // Hard 4 MiB body cap
    req.sock = sock;
    let body_start = hdr_end + 4;
    let total_need = body_start + cl;
    while carry.len < total_need {
        let n = await net::read_async(sock, carry, 8192, timeout_ms);
        if n <= 0 { carry.clear(); return -1; }
    }
    if cl > 0 { req_set_body(req, carry[body_start..total_need]); }
    // Preserve any pipelined next-request bytes left in `carry`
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

Inspect every defense built into these 40 lines:
- **Slowloris & header-flood cap**: If `\r\n\r\n` has not arrived within `65,536` bytes (`64 KiB`) or within `timeout_ms`, the connection is dropped immediately.
- **Clean EOF vs truncated request distinction**: Returning `0` happens **only** when `carry.len == 0 && n == 0` (the peer closed cleanly between requests). If a client drops the socket halfway through headers or body (`carry.len > 0`), it returns `-1` so metrics count an aborted request rather than a clean close.
- **Request smuggling defense**: `http_parse_raw_into_async_req_ka` rejects conflicting `Transfer-Encoding` + `Content-Length` headers, rejects duplicate differing `Content-Length` values, and rejects negative or `> 4 MiB` bodies before allocating `body_ext_ptr`.
- **`HEAD` body suppression**: `write_response_async_ka` accepts `suppress_body: bool` so `HEAD` requests run the same handler, compute the exact `Content-Length`, and suppress the body bytes on the wire in compliance with RFC 9110 §9.3.2.

### 5.3 Graceful Keep-Alive Drain (`AsyncKeepAliveDrain.tla` & `AsyncServerShutdownDrain.tla`)

When Kubernetes sends `SIGTERM`, cutting idle sockets is safe, cutting an in-flight `POST /v1/payments` causes double-charges on client retry, and letting a Keep-Alive client send request #15 after `SIGTERM` prevents the pod from ever exiting.

`kboot_http::AsyncServerHandle` (`kboot_http.k:6587`) coordinates draining through an atomic slab (`draining`, `active_conns`, `max_conns`):
1. `kboot_http::async_server_begin_drain(srv)` flips `draining = 1` atomically and stops accepting new sockets.
2. Each active Keep-Alive task checks `draining` at the boundary between request `k` and request `k+1`:
   - If a request is **currently in-flight**, it finishes executing and writes its response with `Connection: close\r\n` instead of `Connection: keep-alive\r\n`.
   - It then breaks out of the peer loop, closes the socket, and `AsyncPeerLease.dispose()` decrements `active_conns`.
3. `task_scope()`'s `scope.join_all()` waits until `active_conns == 0`, only then closing the listening descriptor and firing `@OnShutdown` hooks in reverse priority order.

`AsyncKeepAliveDrain.tla` verifies `NoPostDrainRequestStarted` (no new request begins after `draining = 1`), `InFlightCompletesWithClose` (every in-flight response carries `Connection: close`), and `ZeroActiveOnShutdown`.

---

## Chapter 6 · Streaming Protocols, RFC 1952 Gzip & RFC 9457 `ProblemDetail`

### 6.1 Non-Blocking SSE (`AsyncSseStream`) & Chunked Streaming (`AsyncChunkedStream`)

LLM token streaming, live deployment logs, and real-time progress feeds cannot buffer a full response body in memory before writing. KBoot provides two `using`-managed streaming primitives (`kboot_http.k:6883-6995`):

```k
@Get("/v1/agent/stream")
async fn kboot_routes::stream_tokens(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let origin = req.header("Origin");
    using var sse = await kboot_http::sse_begin_async(req.sock, origin, "https://app.example.com");
    if !sse.open { return; }
    resp.streamed = true;   // Tell the reactor NOT to write a second buffered HTTP response!

    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\"Hello\"}", "evt-1");
    let _ = await kboot_http::sse_send_async(sse, "token", "{\"delta\":\" world\"}", "evt-2");
    let _ = await kboot_http::sse_send_async(sse, "done", "{}", "evt-3");
}
```

Key protocol invariants enforced inside `sse_begin_async` and `sse_send_async`:
- **Proxy buffering disabled**: `sse_begin_async` writes `Cache-Control: no-cache, no-transform`, `Connection: close`, and `X-Accel-Buffering: no` (preventing Nginx/Envoy from stalling token flush until a 4 KB buffer fills).
- **Header-injection guard**: Before reflecting `Access-Control-Allow-Origin`, `sse_begin_async` checks `!has_ctl_header_char(origin)` (`\r`, `\n`, `\0` rejected) and verifies exact allowlist membership.
- **SSE frame-injection guard**: Every `\r` or `\n` inside an SSE `data` payload is split into properly prefixed `data: <line>\n` lines so untrusted user text containing `\n\nevent: admin\ndata: ...` can never forge a synthetic SSE event.
- **Chunked Transfer-Encoding (`AsyncChunkedStream`)**: `chunked_begin_async` emits `Transfer-Encoding: chunked\r\n\r\n`; each `chunked_write_async` writes `<hex-len>\r\n<payload>\r\n`; `chunked_finish_async` writes the terminal `0\r\n\r\n`. Setting `resp.streamed = true` prevents double-write corruption on the socket.

### 6.2 Pure-K RFC 1952 Gzip & Zip-Bomb Defense

`kboot_http::resp_compress_gzip` (`kboot_http.k:6849-6870`) applies six pre-conditions before running compression:

| Check | Exact Rule in `resp_compress_gzip` | Reason |
| :--- | :--- | :--- |
| 1. Client negotiation | `req_accepts_gzip(req)` — requires `gzip` and rejects `gzip;q=0` / `gzip;q=0.0` (while honoring `q=0.1..0.9`) | RFC 9110 §12.5.3 compliance |
| 2. Status code | Skips `1xx`, `204 No Content`, `304 Not Modified` | Bodyless responses must never carry `Content-Encoding` |
| 3. MIME type | Only `application/json`, `text/*`, `application/javascript`, `application/xml`, `image/svg+xml` | Avoids wasting CPU on already-compressed PNG/JPEG/WOFF2/MP4 |
| 4. Double-encoding | Skips if `Content-Encoding:` is already present | Prevents double-gzipping pre-compressed assets |
| 5. Size floor | Skips if `plen < min_bytes` (default `512` B) | Small payloads pay header overhead and rarely shrink |
| 6. Non-expansion | Skips if `gz.len >= plen` | Never sends a larger compressed payload than plaintext |

When compression succeeds, KBoot replaces the response body and appends **both** `Content-Encoding: gzip` and `Vary: Accept-Encoding` (preventing CDNs from serving gzipped bytes to non-gzip clients).

On the inbound decompression side, `kboot_http::gzip_decompress_safe(src, max_output, out)` (`kboot_http.k:6873`) enforces an unconditional hard ceiling of **16 MiB (`16,777,216` bytes)**—defaulting to `1 MiB` when `max_output <= 0`—so a 10 KB gzip zip bomb expanding to 10 GB of zeros aborts immediately without exhausting RSS.

### 6.3 Machine-Readable Errors: RFC 9457 `ProblemDetail`

Instead of ad-hoc `{"error": "bad"}` strings that differ per endpoint, `kboot_http::resp_problem` (`kboot_http.k:7066`) and `kboot_http::resp_problem_domain_error` (`kboot_http.k:7101`) emit `Content-Type: application/problem+json` conforming to RFC 9457:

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

Every `DomainError` variant maps deterministically to HTTP status codes (`ERR_VALIDATION` -> `422`, `ERR_UNAUTHORIZED` -> `401`, `ERR_FORBIDDEN` -> `403`, `ERR_NOT_FOUND` -> `404`, `ERR_CONFLICT`/`ERR_CONCURRENCY` -> `409`, `ERR_RATE_LIMITED` -> `429`, `ERR_INFRA` -> `503`), and the `traceId` correlates the client error directly to server OTLP spans and structured logs.

---

## Chapter 7 · Zero-Regex 128B LUT Validation, `Patch<T>` & `fields<T>` JSON Codec

### 7.1 Why Regex Validation Is Dangerous on Untrusted Input

Backtracking regular expressions (PCRE / ECMAScript engines) suffer from catastrophic backtracking (ReDoS): a single 60-byte crafted email string can pin a worker thread for seconds. Even linear-time NFA engines allocate state tables and traverse heap bytecode.

`kboot-validation` uses a static **128-byte ASCII bitmask lookup table** (`VAL_ASCII_MASK: u8[128]`, `packages/kboot-validation/kboot_validation.k:265-274`) paired with `checkfree fn` single-pass finite automata:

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
        guard c > 32 && c < 127 else { return false; }  // Proves `c as i64` in 33..126!
        if c == '@' {
            if at >= 0 || i == 0 || i == n - 1 || i > 64 || prev_dot { return false; }
            at = i; prev_dot = false; label_len = 0; label_has_alpha = false;
            continue;
        }
        let m = VAL_ASCII_MASK[c as i64];               // 0 bounds checks: proven by guard!
        if at < 0 {
            if (m & 6) == 0 { return false; }           // bit1 | bit2 (alphanum or ._-+%)
            if c == '.' {
                if i == 0 || prev_dot { return false; } // Rejects leading '.' and '..'
                prev_dot = true;
            } else { prev_dot = false; }
        } else {
            // Domain labels: <= 63 chars, no leading/trailing '-', TLD >= 2 chars with alpha
            ...
        }
    }
    return at > 0 && dot_after_at && label_len >= 2 && label_has_alpha && (n - at - 1) <= 253;
}
```

Because `guard c > 32 && c < 127` dominates `VAL_ASCII_MASK[c as i64]`, the K compiler proves statically that the array load cannot go out of bounds (`checkfree fn`), compiling each character classification to **one L1 cache load and one `AND` instruction**—reaching **`32.11M ops/s`** with strictly O(N) worst-case time and zero heap allocations.

### 7.2 Three-State `Patch<T>` vs Two-State Nullable Fields

In `PATCH /v1/users/{id}`, a JSON payload has **three distinct semantics** for a nullable field like `nickname`:
1. **Field omitted** (`{"email": "a@b.com"}`) -> Leave `nickname` unchanged in the database.
2. **Field explicitly `null`** (`{"nickname": null}`) -> Clear `nickname` to SQL `NULL`.
3. **Field provided with value** (`{"nickname": "roy"}`) -> Update `nickname` to `"roy"`.

Standard `Option<T>` collapses cases (1) and (2) into `None`, forcing developers to choose between accidentally wiping columns on partial updates or making columns impossible to clear. `kboot_validation::Patch<T>` (`kboot_validation.k:32`) models all three explicitly:

```k
enum Patch<T> {
    Missing,        // Key absent from JSON -> do not touch DB column
    Null,           // Key present with literal null -> clear DB column to NULL
    Value(T),       // Key present with typed value -> validate and update column
}
```

### 7.3 Zero-Macro `fields<T>` JSON Codec & `@Sensitive` / `@PublicUrl` Security

`kboot_http::bind_and_validate(req, resp, dst)` combines deserialization and validation into a single compile-time `const for` loop over `fields<T>`:
- Maps wire JSON camelCase names (`@JsonName("customerEmail")`) onto `snake_case` K struct fields without reflection or generated derive macros.
- Evaluates `@Required`, `@MinLen`, `@MaxLen`, `@Range`, `@Email`, `@Uuid`, `@Slug`, `@OneOf`, and `@PublicUrl` in one pass, accumulating **all** field errors into a `ValidationBag` so clients fix every invalid field in one round trip.
- **`@PublicUrl` SSRF defense**: Parses the URL host and rejects `localhost`, `127.0.0.0/8`, `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.169.254` (cloud IMDS), `::1`, `fc00::/7`, IPv4-mapped IPv6 (`::ffff:127.0.0.1`), and pure integer IPv4 encodings (`http://2130706433` = `127.0.0.1`).
- **`@Sensitive` redaction**: Any field marked `@Sensitive` is masked as `"[REDACTED]"` automatically by `to_json_redacted` and structured loggers—preventing passwords, API keys, or webhook secrets from ever landing in log aggregators.

---

## Chapter 8 · Constant-Time Cryptography, Hardened JWT, Argon2id & TOTP MFA

### 8.1 Compiler-Proven Constant-Time Equality (`checkfree fn ct_eq`)

Standard `a == b` stops at the first differing byte. Over a low-jitter LAN (or across thousands of averaged HTTP requests), an attacker can recover an HMAC tag byte-by-byte by measuring nanosecond response deltas.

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

`checkfree fn` forces the K compiler to prove that neither `a[i]` nor `b[i]` emits a bounds-check branch inside the loop; the compiled loop runs in uniform time proportional strictly to `a.len` for HMAC tags, API key SHA-256 digests, CSRF tokens, PBKDF2/Argon2id hashes, TOTP codes, and SCRAM-SHA-256 server signatures.

### 8.2 64-Slot HMAC Midstate Cache (`766.6K ops/s` JWT Sign+Verify)

By RFC 2104, `HMAC-SHA256(K, msg)` computes `SHA256((K' ^ opad) || SHA256((K' ^ ipad) || msg))`. For a short 180-byte JWT signing input, compressing the 64-byte `K' ^ ipad` and `K' ^ opad` blocks accounts for roughly **40% of total SHA-256 compression work**—even though the signing key `K` rarely changes.

`kboot_auth::hmac_sha256_cached_ctx` (`kboot_auth.k:306`) caches the pre-compressed 32-byte `(ipad_state, opad_state)` midstate in a thread-safe 64-slot table keyed by the secret bytes:
- Every JWT sign or verify copies the 32-byte midstate directly into the SHA-256 context and hashes only the message blocks.
- When a secret is rotated or revoked, calling `kboot_auth::hmac_cache_evict(old_key)` zeros and evicts its cached midstate immediately.

### 8.3 Hardened JWT Verification (`jwt_verify_hs256_strict`)

Most JWT vulnerabilities occur *after* signature verification, during JSON claim parsing. Inspect `kboot_auth::jwt_verify_hs256_strict` (`kboot_auth.k:622-688`):

```k
// Selected hardening invariants enforced in jwt_verify_hs256_strict:
json::each_member(pr) { key =>
    if find(key, "\\") >= 0 {
        claim_bad = true;                                    // 1. Rejects unicode-escaped keys ("\u0065xp")
        json::skip(pr);
    } else if key == "exp" {
        if has_exp { claim_bad = true; }                     // 2. Rejects duplicate "exp" smuggling
        exp_val = json::read_int(pr);
        has_exp = true;
    } else if key == "nbf" {
        if has_nbf { claim_bad = true; }                     // 3. Rejects duplicate "nbf"
        nbf_val = json::read_int(pr);
        has_nbf = true;
    } ...
}
let lw = clamp(leeway_sec, 0, 86400);                        // 4. Bounds clock skew leeway <= 24h
let expired = !has_exp || (now_sec - lw >= exp_val);         // 5. Mandatory `exp` (no immortal tokens)
let not_yet = has_nbf && nbf_val > (kboot_ddd::I64_MIN_VAL + lw)
                      && (now_sec < nbf_val - lw);           // 6. Prevents signed i64 underflow on nbf - lw!
```

| Attack Class | How Naive Verifiers Fail | How `jwt_verify_hs256_strict` Defends |
| :--- | :--- | :--- |
| **Algorithm confusion** | Accepts `alg: "none"` or `HS256` signed with an RSA/EC public key | Strict header check pins exact algorithm per key (`HS256` vs `ES256`/`EdDSA`) |
| **Duplicate claim smuggling** | `{"exp": 1000, "exp": 9999999999}` — gateway checks first, backend checks last | Sets `claim_bad = true` on any duplicate `exp`, `nbf`, `iss`, or `aud` |
| **Escaped-key bypass** | `{"\u0065xp": 1000}` bypassed by raw string comparison | Rejects any claim key containing `\` |
| **Integer underflow on `nbf`** | `nbf = -9223372036854775808` wraps `nbf - leeway` to `+∞` | Guards `nbf_val > I64_MIN_VAL + lw` before subtraction |
| **Missing `exp`** | Treats missing `exp` as non-expiring forever | `!has_exp` unconditionally marks token expired |

### 8.4 OWASP #1 Argon2id PHC & Zero-Downtime Legacy Rehash

`kboot_auth::password_hash_argon2id` (`kboot_auth.k:1974`) implements Pure-K RFC 9106 Argon2id with a 16-byte OS CSPRNG salt (`fill_secure_random`) and OWASP defaults (`mem_kib = 19456` / 19 MiB, `iterations = 2`, `parallelism = 1`, `tag_len = 32`), producing standard PHC strings:

```
$argon2id$v=19$m=19456,t=2,p=1$<base64-salt>$<base64-32B-hash>
```

Migrating an existing PBKDF2 user table without forcing password resets takes 6 lines:

```k
// Login handler: transparent PBKDF2 -> Argon2id upgrade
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

`password_verify_auto` dispatches `$argon2*` to Argon2id and `pbkdf2_sha256$` to PBKDF2-SHA256, and **fails closed** (`return false`) on any unrecognized prefix (such as plaintext or MD5 rows).

### 8.5 RFC 6238 TOTP Replay Fencing (`TotpReplayGuard.tla`) & Recovery Codes

Standard RFC 6238 verification checks `[base_step - skew, base_step + skew]`. With `period = 30s` and `skew = 1`, a 6-digit code stays valid for **90 seconds**, allowing a phishing proxy or shoulder-surfer to replay the exact same code seconds after the legitimate user signs in.

`kboot_auth::totp_verify_fenced` (`kboot_auth.k:2056-2085`) eliminates same-window replay without breaking clock-skew tolerance:

```k
let base_step = unix_sec / period;
var matched_step: i64 = -1;
var delta = -skew;
while delta <= skew {
    let s = base_step + delta;
    if s >= 0 && s > last_used_step {             // Strictly monotonic step fence!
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
    last_used_step = matched_step;                // Persist atomically in user MFA row
    return true;
}
return false;
```

Notice two subtle properties:
1. Even after matching `delta = -1`, the loop **continues scanning all remaining steps** (avoiding timing leaks about which skew slot matched) while keeping `matched_step < 0` so the earliest valid step wins.
2. Persist `last_used_step` with a conditional SQL update (`WHERE user_id = ? AND last_used_step < ?`) so two concurrent login requests racing with the same 6-digit code cannot both succeed.

For lost-device recovery, `kboot_auth::recovery_codes_generate` (`kboot_auth.k:2089`) draws from a 32-character unambiguous Crockford-like alphabet (`ABCDEFGHJKLMNPQRSTUVWXYZ23456789` — omitting `0/O/1/I`) in `XXXX-XXXX` format, stores **only** SHA-256 hex digests, and `kboot_auth::recovery_code_consume` scans all slots in constant time and flips the corresponding bit in `used_mask: u64` (`TotpReplayGuard.tla`: 736 large states PASS).

### 8.6 Multi-Algorithm OIDC JWKS (`JwksKeyRotation.tla`) & Double-Buffered TLS 1.3 (`TlsCertRotation.tla`)

- **Sticky JWKS Tombstones**: `kboot_auth::JwksKeyRing` (`kboot_auth.k:1569`) stores every key's pinned algorithm (`ES256` P-256 or `EdDSA` Ed25519) plus a sticky `revoked: bool` tombstone. When `jwks_refresh_json` reloads from an IdP or CDN edge returning a stale snapshot, any `kid` previously revoked remains tombstoned and is never re-activated.
- **Tear-Free TLS 1.3 Rotation**: `TlsCertStore` holds two certificate/key slots (`slot 0`, `slot 1`) plus an atomic active-index and generation counter. Rotating a Let's Encrypt certificate parses PEM, validates the private key matches the leaf public key, and populates the **inactive** slot first. Only after full validation does the active slot index flip atomically—if the new PEM file is truncated mid-write by certbot, the live slot serves uninterrupted traffic with zero torn handshakes.

### 8.7 Part II Anti-Patterns & Diagnostic Checklist

| Anti-Pattern | Failure Mode | KBoot Remedy |
| :--- | :--- | :--- |
| Writing to `resp.json(...)` after `sse_begin_async` | Appends a second HTTP header block into the live SSE stream | Set `resp.streamed = true;` immediately after `sse_begin_async` succeeds |
| Omitting `Vary: Accept-Encoding` when gzipping | Reverse proxy caches gzipped bytes and serves them to plain clients | Use `kboot_http::resp_compress_gzip` which always pairs both headers |
| Accepting raw user-supplied `Patch<T>` as `Option<T>` | Partial `PATCH` wipes omitted nullable columns to `NULL` | Model partial update DTOs with `kboot_validation::Patch<T>` (`Missing` / `Null` / `Value`) |
| Calling `totp_verify_fenced` without atomic DB CAS on `last_used_step` | Two parallel requests with the same 6-digit code both pass | Persist `UPDATE mfa_devices SET last_used_step = ? WHERE user_id = ? AND last_used_step < ?` |
| Replacing a JWKS array wholesale on refresh | Stale CDN edge resurrects a revoked compromised `kid` | Use `kboot_auth::JwksKeyRing` sticky tombstones |

---

Next: **[Part III · Strategic DDD, CQRS Bus & Dual-Engine Persistence →](part3-ddd-persistence-engine.md)**
