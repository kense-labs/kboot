# 第二卷 · 网络 Reactor、线协议栈与纯 K 密码学内核

> **第 5–8 章** · 字节级拆解 KBoot 的 HTTP/1.1 Keep-Alive Reactor、异步流式 SSE/Chunked/Gzip/RFC 9457、128 字节位掩码 LUT 校验器（`32.11M ops/s`），以及纯 K 密码学安全内核（`checkfree fn`、Argon2id、TOTP 防重放、多算法 JWKS 与 TLS 1.3 双缓冲轮换）。

---

## 第 5 章 · `kboot-http` 内核：Prefix8 路由、Keep-Alive 流水线与优雅排空

### 5.1 为什么运行时正则路由器很慢（以及 Prefix8 如何跑到 80.13M ops/s）

传统框架在启动时把路由字符串解析成堆上的基数树或正则状态机，每次请求都要遍历指针并在堆上分配 `Map<String, String>` 路径参数表。KBoot 利用编译期特化彻底消除了这些开销：

1. **方法 + 前 8 字节寄存器快筛（Prefix8）**：静态路径前缀被打包为 64 位整数比较，不匹配的路由仅需 **1 条 CPU 比较指令** 即可直接跳过；
2. **静态优先的特异性排序**：编译期保证精确静态路由（如 `/v1/orders/summary`）永远优先于参数路由（`/v1/orders/{id}`），彻底杜绝声明顺序导致的路由遮蔽；
3. **零堆分配路径参数捕获**：提取出的 `{id}` 直接写入 `Request.param0[128]` 与 `Request.param_buf[256]`（配合 8 组偏移索引 `param_k0/k1/v0/v1[8]`），全程零 `malloc`（实测 `match_route_20_table`：**80.13M ops/s**，`match_route_param`：**31.08M ops/s**）。

### 5.2 HTTP/1.1 Keep-Alive 残余缓冲与在途优雅排空（`AsyncKeepAliveDrain.tla`）

设想客户端在同一条 TCP 长连接上连续流水线发送两个请求（`POST /v1/a` 紧跟 `GET /v1/b`），或者 Kubernetes 在慢接口 `GET /v1/report` 执行到一半时发来 `SIGTERM`：

```
单次 TCP net::read_async() 读入 110 字节：
┌──────────────────────────────────────────┬─────────────────────────────────────┐
│ 请求 #1（64 字节，Content-Length: 2）     │ 请求 #2（46 字节，流水线预达！）      │
└──────────────────────────────────────────┴─────────────────────────────────────┘
  ▲ 由 read_request_async_ka 精确消费         ▲ 紧凑保留在 carry: u8[>..] 中！
```

1. **流水线残余字节保护**：`kboot_http::read_request_async_ka` 仅消费 `header_end + 4 + content_length` 字节，把尾部多读到的字节前移保留在 `carry` 中供下一轮请求直接解码，绝不丢失流水线请求；
2. **RFC 9110 `HEAD` 空体抑制**：`kboot_http::http_serialize_async_response_opts` 在 `is_head == true` 时输出真实 `Content-Length` 但严格省略响应体字节；
3. **不停摆、不截断的优雅停机排空**：当 `kboot_http::async_server_begin_drain(srv)` 置位 `AsyncServerHandle`（`kboot_http.k:6587`）中的原子 `draining` 标志后：
   - 监听循环立即停止 `accept` 新连接（`AsyncServerShutdownDrain.tla` 证明排空期零新接入）；
   - 所有在途 Keep-Alive 连接把**当前正在执行的请求**完整跑完返回 `200 OK`，同时 `serve_peer_task` 因 `!draining` 为假，强制在响应头写入 `Connection: close` 并退出循环；
   - `AsyncPeerLease::dispose()` 通过原子 CAS 递减 `active_conns`，直到归零后 `async_server_wait_drained` 才放行停机。
4. **真实对端 IP 与反代防伪造**：`trust_proxy == false` 时直接通过内核 `net::peer_addr(fd, host, port)` 提取真实对端 IP；仅当 `trust_proxy == true`（位于 Nginx / `kfik` 之后）时解析 `X-Forwarded-For` **最右侧**一跳，杜绝客户端伪造最左侧 `X-Forwarded-For: 127.0.0.1`。

---

## 第 6 章 · 异步流式 SSE、Chunked RAII、RFC 1952 Gzip 与 RFC 9457 错误协议

### 6.1 永不卡死客户端的异步流式响应（`AsyncSseStream` 与 `AsyncChunkedStream`）

在异步路由里调用阻塞写会卡死整条协程，而手工拼装分块传输一旦因异常早退忘写 `0\r\n\r\n`，下游 HTTP/1.1 客户端就会死等至连接超时。KBoot 在 `packages/kboot-http/kboot_http.k:6880-7038` 提供了受 `using` 托管的异步流原语：

- **`AsyncSseStream`（`sse_begin_async` / `sse_send_async` / `sse_keepalive_async`）**：
  - 自动输出 `Content-Type: text/event-stream; charset=utf-8`、`Cache-Control: no-cache, no-transform` 与 `X-Accel-Buffering: no`（直接关闭 Nginx 缓冲，适配 LLM Token 实时流式推送）；
  - **防 CRLF 帧注入**：载荷中的 `\n` / `\r\n` 自动拆分为多行标准 `data: ...`，`event_name` / `event_id` 经 `has_ctl_header_char` 拦截非法控制字符。
- **`AsyncChunkedStream`（`chunked_begin_async` / `chunked_write_async` / `chunked_end_async`）**：
  - 自动跳过空分块（`chunk.len == 0`），避免意外提前发出 `0\r\n\r\n` 终结帧；
  - 离开 `using` 作用域时若未显式调用 `chunked_end_async`，`dispose()` 幂等补发 `0\r\n\r\n`，确保客户端永远干净收尾。

### 6.2 纯 K RFC 1952 Gzip 协商压缩与 16 MiB 防炸弹解压

`kboot_http::resp_compress_gzip(req, resp, min_bytes = 512, level = 6)`（已通过 `AppSettings.gzip_enabled` / `KBOOT_GZIP_ENABLED` 自动接入 `kboot::handle_app_request`）严格守住 5 条边界：

1. **尊重 `gzip;q=0` 显式拒收**：`req_accepts_gzip` 正确区分 `gzip;q=0`（拒绝）与 `gzip;q=0.5`（允许）；
2. **可压缩 MIME 白名单**：仅压缩 `application/json`、`text/*`、`application/javascript`、`application/xml`、`image/svg+xml`，不对图片/已压缩二进制做无用功；
3. **跳过无体状态与已编码响应**：自动跳过 `1xx`、`204`、`304` 及已含 `Content-Encoding:` 的响应；
4. **负压缩保护**：若压缩后 `gz.len >= plain.len`，自动丢弃压缩产物并回落原文；
5. **防压缩炸弹硬上限**：`kboot_http::gzip_decompress_safe` 强制将解压输出封顶于 `min(max_output, 16 MiB)`，从根源阻断 42.zip 内存耗尽攻击。

### 6.3 RFC 9457 `application/problem+json` 与 `Accept` 内容协商

`kboot_http::resp_problem_domain_error(resp, req, err)` 将任意 `kboot_ddd::DomainError` 一键映射为企业标准 RFC 9457 响应体：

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

配合支持 `;q=0` 与 `*/*` 的 `kboot_http::req_accepts_media` 和 `kboot_http::req_prefers_json`，同一路由即可平滑协商浏览器 HTML（Inertia v2）、JSON 与 RFC 9457 错误体。

---

## 第 7 章 · 128 字节位掩码 LUT 校验、零宏 JSON 与防 SSRF

### 7.1 `VAL_ASCII_MASK` 位掩码表解剖（32.11M ops/s 的秘密）

查看 `packages/kboot-validation/kboot_validation.k:265-274`：

```
字节下标 c (0..127) -> 1 字节位掩码（整张表仅占 2 条 L1 缓存行！）：
  bit 0 (1): slug        [a-z 0-9]
  bit 1 (2): alphanum    [a-z A-Z 0-9]
  bit 2 (4): email_extra [. _ - + %]
  bit 3 (8): hex         [0-9 a-f A-F]

典型表项：
  '0'..'9' -> 11 (0b1011 = slug | alphanum | hex)
  'a'..'f' -> 11 (0b1011 = slug | alphanum | hex)
  'g'..'z' ->  3 (0b0011 = slug | alphanum)
  'A'..'F' -> 10 (0b1010 = alphanum | hex)
  '_'      ->  4 (0b0100 = email_extra)
```

在 `checkfree fn is_valid_email_trimmed` 中，`guard c > 32 && c < 127 else { return false; }` 向编译器证明了 `c` 严格落在 `0..127` 范围内，因此 `VAL_ASCII_MASK[c]` 编译为**单条无分支、零越界检查的 `ldrb` 指令**。

### 7.2 三态 `Patch<T>`、`@Sensitive` 与 `@PublicUrl` 防 SSRF

- **`Patch<T>`（`Missing` / `Null` / `Present { value }`）**：精准区分 REST `PATCH` 的三种语义——字段缺席（不更新）、显式 `null`（清空列）与显式新值（覆盖更新）；
- **`@Sensitive` 与 `@JsonIgnore`**：编译期 `fields<T>` 序列化自动将 `@Sensitive` 脱敏为 `"***"`、将 `@JsonIgnore` 从 JSON 响应彻底剔除，新增字段绝不会遗漏；
- **`@PublicUrl`（SSRF 纵深防御）**：在 Webhook 发起外联前严格拦截非 HTTP(S) 协议、环回地址（`127.0.0.0/8`、`::1`、`localhost`）、RFC 1918 内网段、云元数据地址（`169.254.169.254`）与内嵌凭据 URL。

---

## 第 8 章 · 纯 K 密码学与身份认证内核

### 8.1 编译器证明零越界的常量时间比对（`checkfree fn ct_eq`）

见 `packages/kboot-auth/kboot_auth.k:20-27`：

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

`checkfree fn` 让编译器在编译期证明循环体零越界分支、零早退，所有 HMAC 签名、API Key SHA-256 哈希、CSRF Token、密码摘要与 TOTP 验证码比对均免疫时序侧信道攻击。

### 8.2 64 槽 HMAC Midstate 缓存（766.6K ops/s JWT 签验）

标准 `HMAC-SHA256(key, msg)` 每次都要重算 64 字节 `key ^ 0x36`（ipad）与 `key ^ 0x5c`（opad）首块压缩。`kboot_auth::hmac_sha256_cached_ctx`（`kboot_auth.k:306`）在线程安全的 64 槽表中缓存预计算中态，节省约 40% SHA-256 压缩轮次；密钥轮换时调用 `kboot_auth::hmac_cache_evict(old_key)` 立即清除旧中态。

### 8.3 OWASP #1 Argon2id PHC 与零停机透明升级

`kboot_auth::password_hash_argon2id(password, out, mem_kib = 19456, iterations = 2, parallelism = 1)` 使用纯 K RFC 9106 Argon2id 与 16 字节 OS CSPRNG 随机盐输出标准 PHC 字符串。存量 PBKDF2 系统只需在登录热路径调用 `kboot_auth::password_verify_auto`（同时兼容 `$argon2*` 与 `pbkdf2_sha256$`，未知格式 Fail-Closed），登录成功后检测 `kboot_auth::password_needs_rehash` 即可无感升级为 Argon2id。

### 8.4 RFC 6238 TOTP 防重放围栏（`TotpReplayGuard.tla`）

**经典漏洞**：普通 RFC 6238 校验在 `[step - skew, step + skew]`（`skew=1` 时达 90 秒）内放行验证码，攻击者钓鱼截获 6 位动态码后可在数秒内重放登录另一会话。

**KBoot 围栏**（`kboot_auth::totp_verify_fenced`，`kboot_auth.k:2056-2085`）：
- 常量时间遍历时间窗时严格跳过所有 `s <= last_used_step` 的时间步；
- 仅当 `matched_step > last_used_step` 才放行并单调推进 `last_used_step = matched_step`；
- 一次性恢复码（`recovery_codes_generate` / `recovery_code_consume`）仅落库 SHA-256 摘要，核销时置位 `used_mask` 永不复用（`TotpReplayGuard.tla` 736 态 PASS）。

### 8.5 多算法 OIDC JWKS（`ES256` + `EdDSA`）与 TLS 1.3 双缓冲热轮换

- **抗算法混淆与吊销墓碑（`JwksKeyRotation.tla`）**：每个 `JwksKeyEntry` 绑定精确 `alg`（`ES256` / `EdDSA`），彻底杜绝 `alg:none` 与 HS/RS 混淆；吊销 `kid` 写入粘性墓碑，即使上游 CDN 返回陈旧 JWKS 快照，`jwks_refresh_json` 也绝不复活已吊销密钥。
- **双缓冲 TLS 1.3 证书热轮换（`TlsCertRotation.tla`）**：`TlsCertStore` 维护双槽位与单调代际号，新证书/私钥先在非活动槽解析与密钥匹配校验，全部合法后再原子切换活动槽，坏证书零污染、在途握手永不读到撕裂快照。

---

下一卷：**[第三卷 · 战略 DDD、CQRS 总线与双引擎持久化 →](part3-ddd-persistence-engine.md)**
