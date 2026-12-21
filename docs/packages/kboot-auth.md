# `kboot-auth`: Pure-K Argon2id, SHA-256, HMAC, PBKDF2 & Constant-Time Comparison

> **Package**: `packages/kboot-auth/kboot_auth.k` (100% Pure K, zero OpenSSL/libsodium)  
> **Role**: Cryptographic primitives in Pure K — OWASP #1 RFC 9106 Argon2id PHC password hashing + zero-downtime delegating verifier (`password_verify_auto`), SHA-256, midstate-cached HMAC-SHA256 (`1.77M ops/s` JWT verify), PBKDF2-HMAC-SHA256, Ed25519/ES256 JWKS, OS CSPRNG randomness, and timing-safe `checkfree fn ct_eq`.

## 1. Cryptographic API Reference

| Function | Signature | Security & Performance |
| :--- | :--- | :--- |
| `ct_eq` | `ct_eq(a, b) -> bool` | Constant-time byte comparison — prevents timing side-channel leaks |
| `sha256` / `sha256_hex` | `sha256(data) -> u8[32]` | FIPS 180-4 Pure-K implementation |
| `hmac_sha256` / `hmac_sha256_hex` | `hmac_sha256(key, msg) -> u8[32]` | Thread-safe 64-slot key midstate cache (`hmac_cache_evict` clears rotated keys) |
| `fill_secure_random` | `fill_secure_random(out: u8[:])` | OS CSPRNG (`arc4random_buf` / `getrandom`) |
| `password_hash_argon2id` / `password_verify_argon2id` | `password_hash_argon2id(pw, out&, mem_kib=19456, iters=2, p=1)` | **OWASP #1 Recommended**: Pure-K RFC 9106 Argon2id PHC (`$argon2id$v=19$m=19456,t=2,p=1$...`) with 16B CSPRNG salt |
| `password_verify_auto` / `password_needs_rehash` | `password_verify_auto(pw, stored) -> bool` | Zero-downtime delegating verifier (supports `$argon2*` + legacy `pbkdf2_sha256$`) & transparent login rehash check |
| `password_hash` / `password_verify` | `password_hash(pw, iters, out&)` | Legacy PBKDF2-HMAC-SHA256 verified with `ct_eq` |
| `totp_generate_secret` / `totp_provisioning_uri` / `totp_code` / `totp_verify_fenced` | `totp_verify_fenced(secret, code, unix_sec, last_used_step&, skew=1)` | Pure-K RFC 6238 TOTP MFA with strict monotonic step-window replay fencing (`TotpReplayGuard.tla`) |
| `recovery_codes_generate` / `recovery_code_consume` | `recovery_code_consume(code, hashes, used_mask&) -> bool` | SHA-256 hashed single-use MFA recovery codes verified in constant time |
| `base64url_encode` / `base64url_decode` | `base64url_decode(src, out&) -> bool` | Strict RFC 4648 URL-safe Base64 without padding |
| `hex_encode` / `hex_decode` / `mask_secret` | Utility codecs & masking | Strict hex decoding and safe UI display masking |

```k
var phash: u8[>..] = [];
assert(kboot_auth::password_hash_argon2id("CorrectHorseBatteryStaple!", phash));
assert(kboot_auth::password_verify_auto("CorrectHorseBatteryStaple!", phash[..]));
// Transparent zero-downtime upgrade from legacy PBKDF2 hashes on login:
if kboot_auth::password_needs_rehash(phash[..]) { /* re-hash with Argon2id */ }
```

- Next: [JWT Key Rotation & RBAC](kboot-auth-jwt-rbac.html) · [API Keys, Cookies, CSRF & PKCE](kboot-auth-apikey-pkce.html)
