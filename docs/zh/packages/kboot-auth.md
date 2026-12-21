# `kboot-auth`：100% 纯 K Argon2id、密码学原语、常量时间比较与密码哈希

> **所属子包**：`packages/kboot-auth/kboot_auth.k`（100% Pure K，零 OpenSSL / libsodium 依赖）  
> **核心职责**：提供 OWASP 首选纯 K RFC 9106 Argon2id PHC 密码哈希与零停机多格式委派校验（`password_verify_auto` / `password_needs_rehash`）、SHA-256、HMAC-SHA256（带 64 槽密钥 midstate 缓存）、PBKDF2-HMAC-SHA256、Ed25519 / ES256 JWKS、Base64url / Hex、OS CSPRNG 与 `checkfree fn ct_eq`。

## 1. 纯 K 密码学原语与安全设计

| 函数 | 签名 | 安全特性与性能 |
| :--- | :--- | :--- |
| `ct_eq` | `ct_eq(a, b) -> bool` | **常量时间字节比较**：逐字节按位异或累积，杜绝 JWT 签名、API Key、CSRF 令牌的时序侧信道破解 |
| `sha256` / `sha256_hex` | `sha256(data) -> u8[32]` | FIPS 180-4 标准纯 K 实现，零堆分配 |
| `hmac_sha256` / `hmac_sha256_hex` | `hmac_sha256(key, msg) -> u8[32]` | 内部通过 `hmac_sha256_cached_ctx` 缓存密钥 ipad/opad midstate（加锁并发安全），热路径 JWT 验签高达 **1.77M ops/s** |
| `hmac_cache_evict` | `hmac_cache_evict(key)` | 密钥轮换吊销时主动从 midstate 缓存清除旧密钥 |
| `fill_secure_random` | `fill_secure_random(out: u8[:])` | 直接调用操作系统 CSPRNG（macOS `arc4random_buf` / Linux `getrandom`） |
| `password_hash_argon2id` / `password_verify_argon2id` | `password_hash_argon2id(pw, out, mem_kib=19456, iters=2, p=1)` | **OWASP 首选推荐**：纯 K RFC 9106 Argon2id PHC（`$argon2id$v=19$m=19456,t=2,p=1$...`）+ 16B CSPRNG 随机盐，抗 GPU/ASIC 暴力破解 |
| `password_verify_auto` / `password_needs_rehash` | `password_verify_auto(pw, stored) -> bool` | 零停机多格式委派验证（同时兼容 `$argon2*` 与存量 `pbkdf2_sha256$`），配合 `password_needs_rehash` 实现登录期透明升级 |
| `password_hash` / `password_verify` | `password_hash(password, iterations, out)` | 存量兼容 PBKDF2-HMAC-SHA256，使用 `ct_eq` 常量时间比对派生摘要 |
| `totp_generate_secret` / `totp_provisioning_uri` / `totp_code` / `totp_verify_fenced` | `totp_verify_fenced(secret, code, unix_sec, last_used_step&, skew=1)` | 纯 K RFC 6238 TOTP 多因素认证，严格单调时间步围栏杜绝同窗口重放（经 `TotpReplayGuard.tla` 验证） |
| `recovery_codes_generate` / `recovery_code_consume` | `recovery_code_consume(code, hashes, used_mask&) -> bool` | SHA-256 哈希落库的一次性 MFA 恢复码，常量时间核销且不可复用 |
| `base64url_encode` / `base64url_decode` | `base64url_decode(src, out) -> bool` | 无填充 RFC 4648 URL-safe Base64，严格拒绝非法字符与非规范尾比特 |
| `hex_encode` / `hex_decode` | `hex_decode(src, out) -> bool` | 严格校验偶数长度与合法十六进制字符 |
| `mask_secret` | `mask_secret(s, out)` | 保留极短前后缀并遮蔽中间主体，用于管理后台安全回显 |

## 2. 密码哈希与常量时间校验实战

```k
import kboot_auth;

fn register_user_password(plaintext: const u8[:], stored_out: u8[>..]& ) -> bool {
    // 默认采用 OWASP 推荐参数：m=19456 KiB (19 MiB), t=2, p=1
    return kboot_auth::password_hash_argon2id(plaintext, stored_out);
}

fn login_verify(plaintext: const u8[:], stored_hash: const u8[:]) -> bool {
    // 同时支持新 Argon2id 与历史 PBKDF2 哈希，登录成功后可检测 password_needs_rehash 透明升级
    return kboot_auth::password_verify_auto(plaintext, stored_hash);
}
```

## 3. 安全红线与常见陷阱

- **绝不用 `==` 比对任何签名或令牌哈希**：只要涉及 HMAC、API Key 哈希、CSRF Token 或 Webhook 签名，一律使用 `kboot_auth::ct_eq(a, b)`。
- **绝不把明文密码或原始密钥写入数据库**：密码使用 `password_hash`，API Key / PAT 使用 `api_key_generate` 仅落库 SHA-256 哈希。
- **轮换密钥后清理缓存**：吊销旧 HMAC 密钥时建议同步调用 `hmac_cache_evict(old_secret)`（`JwtKeyRing::revoke` 已自动处理吊销拦截）。

- 下一篇：[kboot-auth · JWT 零停机轮换、RBAC 与 ACL](kboot-auth-jwt-rbac.html) · [kboot-auth · API Key、Cookie、CSRF 与 OAuth PKCE](kboot-auth-apikey-pkce.html)
- 教材配套：[第 2 章 · HTTP 路由、JWT 轮换与 128B LUT 校验](../tutorial/ch02-http-validation.html)
