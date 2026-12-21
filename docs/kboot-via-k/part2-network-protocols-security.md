# Part II · Network Reactor, Wire Protocols & Pure-K Cryptography

> **Chapters 5–8** · Byte-level anatomy of KBoot's HTTP/1.1 Keep-Alive reactor, streaming SSE/Chunked/Gzip/RFC 9457 engines, 128-byte ASCII LUT validator (`32.11M ops/s`), and Pure-K cryptographic security kernels (`checkfree fn`, Argon2id, TOTP MFA, multi-alg JWKS, TLS 1.3).

---

## Chapter 5 · Inside `kboot-http`: Prefix8 Dispatch, Keep-Alive & Graceful Drain

### 5.1 Why Runtime Regex Routers Burn CPU Cycles (and How Prefix8 Hits 80.13M ops/s)

Traditional routers parse route strings into heap-allocated radix trees or regex automata at startup, then walk pointers and allocate `Map<String, String>` parameter bags on every request. KBoot exploits compile-time specialization:

1. **Method + First-8-Bytes Rejection (`Prefix8`)**: Every static route prefix packs up to 8 ASCII bytes into a single `u64` register comparison. Rejecting a non-matching route takes **1 CPU compare instruction** instead of calling `memcmp`.
2. **Specificity Ordering**: Exact static segments beat parameterized segments (`/v1/orders/summary` is always checked before `/v1/orders/{id}`), preventing shadowing bugs regardless of declaration order.
3. **Zero-Alloc Path Parameter Capture**: Matched `{id}` parameters are copied directly into `Request.param0[128]` and `Request.param_buf[256]` (with 8 index pairs `param_k0/k1/v0/v1[8]`)—zero heap allocations per request (`match_route_20_table`: **80.13M ops/s**, `match_route_param`: **31.08M ops/s**).

### 5.2 HTTP/1.1 Keep-Alive Carry Buffer & In-Flight Drain (`AsyncKeepAliveDrain.tla`)

Consider what happens when a client pipelines two HTTP/1.1 requests on one TCP connection (`POST /v1/a` immediately followed by `GET /v1/b`), or when Kubernetes sends `SIGTERM` while a slow `GET /v1/report` is mid-execution:

```
TCP socket read_async() delivers 110 bytes in one syscall:
┌──────────────────────────────────────────┬─────────────────────────────────────┐
│ Request #1 (64 bytes, Content-Length: 2) │ Request #2 (46 bytes, pipelined!)   │
└──────────────────────────────────────────┴─────────────────────────────────────┘
  ▲ consumed by read_request_async_ka        ▲ preserved in `carry: u8[>..]`!
```

1. **Pipelined Carry Preservation**: `kboot_http::read_request_async_ka(sock, timeout_ms, carry, req, keep_alive_out)` parses strictly `header_end + 4 + content_length` bytes and compacts any trailing bytes to the front of `carry` for the next loop iteration—never discarding pipelined requests.
2. **RFC 9110 `HEAD` Suppression**: `kboot_http::http_serialize_async_response_opts(resp, keep_alive, is_head, wire)` emits the exact `Content-Length` header while omitting the response body bytes when `is_head == true`.
3. **Graceful Drain Without Truncating In-Flight Work**: When `kboot_http::async_server_begin_drain(srv)` flips the atomic `draining` word in `AsyncServerHandle` (`kboot_http.k:6587`):
   - The accept loop stops accepting new peers immediately (`AsyncServerShutdownDrain.tla`: zero accepts after drain).
   - Every in-flight Keep-Alive peer finishes its **current** request cleanly (`200 OK`), but `serve_peer_task` evaluates `let keep_alive = app.keepalive_enabled && client_ka && !draining && ...;`—forcing `Connection: close` on the response and exiting the peer loop cleanly!
   - `AsyncPeerLease::dispose()` decrements `active_conns` atomically via CAS so `async_server_wait_drained` returns only when `active_conns == 0`.
4. **Peer IP & Spoof-Resistant Proxy Parsing**: In `apply_trusted_proxy_ip`, when `trust_proxy == false`, KBoot reads the kernel's true peer IP via `net::peer_addr(fd, host, port)`. Only when `trust_proxy == true` (behind Nginx / `kfik`) does it parse the **rightmost** hop of `X-Forwarded-For`—blocking client-forged leftmost headers (`X-Forwarded-For: 127.0.0.1`).

---

## Chapter 6 · Streaming SSE, Chunked RAII, RFC 1952 Gzip & RFC 9457 Errors

### 6.1 Async Streaming Without Hung Clients (`AsyncSseStream` & `AsyncChunkedStream`)

Blocking `net::write_all` inside an async route stalls the entire worker coroutine. KBoot provides cancel-safe, `using`-managed async streaming handles (`packages/kboot-http/kboot_http.k:6880-7038`):

- **`AsyncSseStream` (`sse_begin_async` / `sse_send_async` / `sse_keepalive_async`)**:
  - Sends `Content-Type: text/event-stream; charset=utf-8`, `Cache-Control: no-cache, no-transform`, and `X-Accel-Buffering: no` (disabling Nginx buffering for real-time LLM token streaming!).
  - **CRLF Injection Defense**: Any `\n` or `\r\n` inside `data` is split into separate RFC-compliant `data: ...` lines; `event_name` and `event_id` reject control characters via `has_ctl_header_char`.
- **`AsyncChunkedStream` (`chunked_begin_async` / `chunked_write_async` / `chunked_end_async`)**:
  - Ignores zero-length writes (`chunk.len == 0`) so an empty buffer can never accidentally emit a premature `0\r\n\r\n` EOF marker!
  - Encodes exact hex chunk headers (`<hex_len>\r\n<bytes>\r\n`).
  - **RAII Auto-Termination**: If a handler exits early without calling `chunked_end_async`, `dispose(stream)` writes the terminating `0\r\n\r\n` once (idempotently) so HTTP/1.1 clients never hang until socket timeout.

### 6.2 Pure-K RFC 1952 Gzip Negotiation & Zip-Bomb Hardening

`kboot_http::resp_compress_gzip(req, resp, min_bytes = 512, level = 6)` (wired automatically into `kboot::handle_app_request` via `AppSettings.gzip_enabled` / `KBOOT_GZIP_ENABLED`) enforces five RFC 9110 / RFC 1952 invariants:

1. **Explicit `q=0` Respect**: `req_accepts_gzip` honors `Accept-Encoding: gzip;q=0` as an explicit opt-out (while allowing `gzip;q=0.5`).
2. **Content-Type Filter**: Compresses only compressible MIME types (`application/json`, `text/*`, `application/javascript`, `application/xml`, `image/svg+xml`); never wastes CPU re-compressing PNG/JPEG/WASM.
3. **Skip Existing Encoding & No-Body Statuses**: Skips `1xx`, `204`, `304`, and responses already carrying `Content-Encoding:`.
4. **Never-Inflate Guard**: If `gz.len >= plain.len` (e.g., high-entropy or tiny payloads), discards the compressed buffer and serves the original bytes untouched.
5. **16 MiB Zip-Bomb Cap**: `kboot_http::gzip_decompress_safe(src, max_output, out)` clamps decompression output to `min(max_output, 16 MiB)`—stopping 42.zip-style OOM attacks deterministically.

### 6.3 RFC 9457 `application/problem+json` & `Accept` Content Negotiation

Enterprise REST clients expect machine-readable error contracts rather than ad-hoc JSON. `kboot_http::resp_problem_domain_error(resp, req, err)` translates any `kboot_ddd::DomainError` into RFC 9457 format:

```json
{
  "type": "urn:kboot:error:order_exists",
  "title": "Conflict",
  "status": 409,
  "detail": "Order \"ord_1\" already exists",
  "instance": "/v1/orders",
  "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736"
}
```

Paired with `kboot_http::req_accepts_media(req, media_type)` (respecting `;q=0` and `*/*`) and `kboot_http::req_prefers_json(req)`, a single route cleanly negotiates HTML (Inertia v2) vs JSON vs RFC 9457 ProblemDetail.

---

## Chapter 7 · 128-Byte LUT Validation, Zero-Macro JSON & SSRF Defense

### 7.1 Anatomy of the 128-Byte ASCII Bitmask LUT (`32.11M ops/s`)

Look at `VAL_ASCII_MASK` in `packages/kboot-validation/kboot_validation.k:265-274`:

```
Byte index c (0..127) -> 1-byte bitmask in L1 cache (entire table = 2 cache lines!):
  bit 0 (1): slug        [a-z 0-9]
  bit 1 (2): alphanum    [a-z A-Z 0-9]
  bit 2 (4): email_extra [. _ - + %]
  bit 3 (8): hex         [0-9 a-f A-F]

Example values:
  '0'..'9' -> 11 (0b1011 = slug | alphanum | hex)
  'a'..'f' -> 11 (0b1011 = slug | alphanum | hex)
  'g'..'z' ->  3 (0b0011 = slug | alphanum)
  'A'..'F' -> 10 (0b1010 = alphanum | hex)
  '_'      ->  4 (0b0100 = email_extra)
```

Inside `checkfree fn is_valid_email_trimmed(s: const u8[:])`, the guard `guard c > 32 && c < 127 else { return false; }` proves to the K compiler that `c` is strictly within `0..127`. The subsequent lookup `VAL_ASCII_MASK[c]` compiles to **one single `ldrb` instruction with ZERO runtime bounds check and ZERO branch misprediction**.

### 7.2 Tri-State `Patch<T>`, `@Sensitive` & `@PublicUrl` SSRF Defense

- **`Patch<T>` (`Missing` vs `Null` vs `Present { value }`)**: Solves the classic REST `PATCH` ambiguity—omitting `"nickname"` leaves the DB column untouched (`Patch.Missing`), sending `"nickname": null` clears it (`Patch.Null`), and sending `"nickname": "Roy"` updates it (`Patch.Present`).
- **`@Sensitive` + `@JsonIgnore`**: Compile-time `fields<T>` serializers redact `@Sensitive` fields (`"***"`) in logs and omit `@JsonIgnore` fields from JSON responses automatically—impossible to forget on a new field.
- **`@PublicUrl` (SSRF Hardening)**: Rejects non-HTTP(S) schemes (`file://`, `gopher://`), loopback (`127.0.0.0/8`, `::1`, `localhost`), RFC 1918 private nets (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local cloud metadata (`169.254.169.254`), and embedded credentials (`user:pass@host`) before an outbound webhook ever touches `net::connect_tcp`.

---

## Chapter 8 · Pure-K Cryptography & Identity Kernel

### 8.1 Compiler-Proven Constant-Time Execution (`checkfree fn ct_eq`)

In `packages/kboot-auth/kboot_auth.k:20-27`:

```k
checkfree fn ct_eq(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    var diff: u8 = 0;
    for i in 0..a.len {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}
```

Why `checkfree fn`? The K compiler mathematically proves at compile time that `a[i]` and `b[i]` cannot panic or branch on bounds inside the loop, preventing early-exit timing side channels across HMAC signatures, API key SHA-256 hashes, CSRF tokens, PBKDF2 digests, and TOTP codes.

### 8.2 64-Slot HMAC Midstate Cache (`766.6K ops/s` JWT Sign+Verify)

Computing `HMAC-SHA256(key, msg)` normally hashes the 64-byte `key ^ 0x36` (ipad) and `key ^ 0x5c` (opad) blocks on **every single call**. `kboot_auth::hmac_sha256_cached_ctx` (`kboot_auth.k:306`) caches the pre-hashed `(ipad_state, opad_state)` midstate in a thread-safe 64-slot table—cutting per-JWT SHA-256 compression rounds by ~40%. When a secret rotates, `kboot_auth::hmac_cache_evict(old_key)` scrubs the retired midstate immediately.

### 8.3 OWASP #1 Argon2id PHC & Zero-Downtime Legacy Rehash

`kboot_auth::password_hash_argon2id(password, out, mem_kib = 19456, iterations = 2, parallelism = 1)` implements Pure-K RFC 9106 Argon2id with a 16-byte OS CSPRNG salt (`arc4random_buf` / `getrandom`), emitting standard PHC strings (`$argon2id$v=19$m=19456,t=2,p=1$<salt>$<hash>`).

**Zero-Downtime Migration Pattern** (upgrading existing PBKDF2 users without forcing password resets):
1. On login, call `kboot_auth::password_verify_auto(plaintext, stored)`—automatically dispatches `$argon2*` or legacy `pbkdf2_sha256$` and fails closed on any unknown scheme.
2. If login succeeds and `kboot_auth::password_needs_rehash(stored)` returns `true`, re-hash with `password_hash_argon2id` and update the user row transparently.

### 8.4 RFC 6238 TOTP MFA Replay Fencing (`TotpReplayGuard.tla`)

**The Failure Mode**: Standard RFC 6238 verification accepts any code in `[step - skew, step + skew]` (90 seconds for `skew = 1, period = 30`). An attacker who intercepts a 6-digit code via phishing can replay it 5 seconds later against a second login session.

**KBoot's Guard** (`kboot_auth::totp_verify_fenced`, `kboot_auth.k:2056-2085`):
- Scans `[base_step - skew, base_step + skew]` in constant time, **strictly skipping every `s <= last_used_step`**.
- Only when `matched_step > last_used_step` does it accept and atomically advance `last_used_step = matched_step`.
- Single-use recovery codes (`recovery_codes_generate` / `recovery_code_consume`) store only SHA-256 hex digests and flip a permanent bit in `used_mask` upon redemption (`TotpReplayGuard.tla`: `NoCodeReplay`, `MonotonicLastStep`, `RecoveryCodeSingleUse` — 736 large states PASS).

### 8.5 Multi-Algorithm OIDC JWKS (`ES256` + `EdDSA`) & TLS 1.3 Cert Rotation

- **Algorithm Confusion & Zombie Key Resurrection Defense (`JwksKeyRotation.tla`)**:
  - Every `JwksKeyEntry` pins its exact `alg` (`ES256` ECDSA P-256 or `EdDSA` Ed25519)—an `HS256` or `alg:none` header can never hijack an asymmetric key.
  - Revoking a `kid` writes a **sticky tombstone** (`revoked = true`). Even if an upstream CDN returns a stale JWKS JSON containing the revoked `kid`, `jwks_refresh_json` preserves the tombstone and refuses to resurrect the compromised key.
- **Double-Buffered TLS 1.3 Hot-Rotation (`TlsCertRotation.tla`)**:
  - `TlsCertStore` maintains two slots (`slot 0` and `slot 1`) plus a monotonic generation counter. New PEM certs/keys are parsed and key-matched into the **inactive** slot before atomically flipping the active index—if the new cert is malformed, the live slot stays 100% intact and active handshakes never see a torn snapshot.

---

Next: **[Part III · Strategic DDD, CQRS Bus & Dual-Engine Persistence →](part3-ddd-persistence-engine.md)**
