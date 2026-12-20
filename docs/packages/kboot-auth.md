# `kboot-auth`: Pure-K SHA-256, HMAC, PBKDF2 & Constant-Time Comparison

> **Package**: `packages/kboot-auth/kboot_auth.k` (1,214 LOC, 100% Pure K, zero OpenSSL/libsodium)  
> **Role**: Cryptographic primitives in Pure K — SHA-256, midstate-cached HMAC-SHA256 (`1.77M ops/s` JWT verify), PBKDF2-HMAC-SHA256 password hashing, OS CSPRNG randomness, and timing-safe `ct_eq`.

## 1. Cryptographic API Reference

| Function | Signature | Security & Performance |
| :--- | :--- | :--- |
| `ct_eq` | `ct_eq(a, b) -> bool` | Constant-time byte comparison — prevents timing side-channel leaks |
| `sha256` / `sha256_hex` | `sha256(data) -> u8[32]` | FIPS 180-4 Pure-K implementation |
| `hmac_sha256` / `hmac_sha256_hex` | `hmac_sha256(key, msg) -> u8[32]` | Thread-safe 64-slot key midstate cache (`hmac_cache_evict` clears rotated keys) |
| `fill_secure_random` | `fill_secure_random(out: u8[:])` | OS CSPRNG (`arc4random_buf` / `getrandom`) |
| `password_hash` / `password_verify` | `password_hash(pw, iters, out&)` | Random 16-byte salt + PBKDF2-HMAC-SHA256 verified with `ct_eq` |
| `base64url_encode` / `base64url_decode` | `base64url_decode(src, out&) -> bool` | Strict RFC 4648 URL-safe Base64 without padding |
| `hex_encode` / `hex_decode` / `mask_secret` | Utility codecs & masking | Strict hex decoding and safe UI display masking |

```k
var phash: u8[>..] = [];
kboot_auth::password_hash("CorrectHorseBatteryStaple!", 100000, phash);
assert(kboot_auth::password_verify("CorrectHorseBatteryStaple!", phash[..]));
```

- Next: [JWT Key Rotation & RBAC](kboot-auth-jwt-rbac.html) · [API Keys, Cookies, CSRF & PKCE](kboot-auth-apikey-pkce.html)
