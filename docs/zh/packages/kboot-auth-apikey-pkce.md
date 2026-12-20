# `kboot-auth`：只存哈希 API Key、签名 Cookie、CSRF、签名 URL 与 OAuth PKCE

> **源码位置**：`packages/kboot-auth/kboot_auth.k`（L501–L517, L805–L958, L1101–L1173）  
> **核心职责**：覆盖 Web 与开放平台所需的全部外围安全凭证——只落库 SHA-256 哈希的 API Key / PAT、防篡改签名 Cookie、会话绑定 CSRF 令牌、限时防篡改签名 URL，以及 OAuth 2.1 强制要求 的 PKCE S256 校验。

## 1. 完整凭证安全 API 参考

| 场景 | 函数 | 签名 | 安全保障 |
| :--- | :--- | :--- | :--- |
| **API Key** | `api_key_generate` / `api_key_verify` | `api_key_generate(prefix, raw_out&, hash_out&)` | 返回一次性的明文 `kb_live_<rand>` 给用户，数据库仅持久化 `hash_out`（SHA-256 Hex）；验密走 `ct_eq` |
| **个人令牌 PAT** | `pat_generate` / `pat_verify` | `pat_generate(prefix, tok_out&, hash_out&)` | 与 API Key 同源只存哈希模型，面向开发者 CLI / CI 令牌 |
| **随机令牌** | `generate_token` / `generate_pairing_code` | `generate_token(prefix, n_bytes, out&)` | OS CSPRNG 生成高熵随机令牌或人类可读设备配对码 |
| **签名 Cookie** | `cookie_sign` / `cookie_verify` | `cookie_verify(signed_val, secret, val_out&) -> bool` | HMAC-SHA256 保护会话 ID 不被客户端篡改 |
| **CSRF 防护** | `csrf_generate` / `csrf_verify` | `csrf_verify(session_id, token, secret) -> bool` | 将随机 nonce 与 `session_id` 经 HMAC 绑定，阻止跨站伪造表单提交 |
| **限时签名 URL** | `signed_url_create` / `signed_url_verify` | `signed_url_verify(full_url, now_sec, secret) -> bool` | 为文件下载/邮箱验证链接附加 `expires` 与 `sig` 参数，过期或篡改任意查询参数即拒 |
| **OAuth PKCE** | `oauth_issue_code` / `pkce_s256_challenge` / `oauth_verify_pkce_exchange` | `oauth_verify_pkce_exchange(verifier, challenge, method) -> bool` | 严格强制 `S256`（SHA-256 + Base64url），防止授权码截获重放攻击 |

## 2. 实战代码配方

### A. 仅落库哈希的 API Key 签发与校验

```k
var raw_key: u8[>..] = [];
var sha256_hash: u8[>..] = [];
kboot_auth::api_key_generate("kb_live", raw_key, sha256_hash);

// 1. 数据库只保存 sha256_hash（即使拖库也无法还原 raw_key）
// 2. 仅在创建响应中一次性向用户展示 raw_key
assert(kboot_auth::api_key_verify(raw_key[..], sha256_hash[..]));
assert(!kboot_auth::api_key_verify("kb_live_wrong", sha256_hash[..]));
```

### B. OAuth 2.1 PKCE S256 交换验证

```k
var challenge: u8[>..] = [];
let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
kboot_auth::pkce_s256_challenge(verifier, challenge);

// 令牌换取阶段校验客户端提交的 code_verifier 与先前存储的 code_challenge
assert(kboot_auth::oauth_verify_pkce_exchange(verifier, challenge[..], "S256"));
assert(!kboot_auth::oauth_verify_pkce_exchange("wrong_verifier", challenge[..], "S256"));
```

### C. 限时文件下载签名 URL

```k
var signed: u8[>..] = [];
let now = kboot_ddd::now_sec();
kboot_auth::signed_url_create("/v1/exports/inv_42.pdf?tenant=acme", now + 300, secret, signed);

// 有效期内验证通过；篡改 query 或过期后全部返回 false
assert(kboot_auth::signed_url_verify(signed[..], now + 60, secret));
assert(!kboot_auth::signed_url_verify(signed[..], now + 301, secret));
```

## 3. 安全检查清单

- **Cookie 属性**：搭配 `resp.cookie(name, signed_val, "/", 86400, true, true, "Lax")` 同时开启 `HttpOnly`、`Secure` 与 `SameSite=Lax`。
- **禁止明文 PKCE (`plain`)**：生产环境仅接受 `"S256"` 方法。

- 上一篇：[kboot-auth · JWT 零停机轮换与 RBAC](kboot-auth-jwt-rbac.html)
- 实战项目：[examples/saas_console/](../../../examples/saas_console/tests/test_saas_console.k.html)
