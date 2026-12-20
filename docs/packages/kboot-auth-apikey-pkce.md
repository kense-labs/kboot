# `kboot-auth`: Hashed API Keys, Signed Cookies, CSRF, Signed URLs & OAuth PKCE

> **Source**: `packages/kboot-auth/kboot_auth.k` (L501–L517, L805–L958, L1101–L1173)  
> **Role**: Complete web and developer-platform credential helpers where plaintext secrets are never persisted to the database.

## 1. Credential Security API Reference

| Use Case | Functions | Security Property |
| :--- | :--- | :--- |
| **API Keys / PATs** | `api_key_generate`, `api_key_verify`, `pat_generate`, `pat_verify` | Displays plaintext once; stores SHA-256 hex digest only; verifies via `ct_eq` |
| **Random Tokens** | `generate_token(prefix, n_bytes, out&)`, `generate_pairing_code(out&)` | Backed by OS CSPRNG (`fill_secure_random`) |
| **Signed Cookies** | `cookie_sign`, `cookie_verify` | HMAC-SHA256 integrity-protected session cookies |
| **CSRF Protection** | `csrf_generate`, `csrf_verify` | Session-bound HMAC anti-CSRF tokens |
| **Signed URLs** | `signed_url_create`, `signed_url_verify` | Time-limited tamper-proof download/verification URLs |
| **OAuth 2.1 PKCE** | `oauth_issue_code`, `pkce_s256_challenge`, `oauth_verify_pkce_exchange` | Enforces `S256` SHA-256 Base64url challenge verification |

```k
var raw_key: u8[>..] = [];
var key_hash: u8[>..] = [];
kboot_auth::api_key_generate("kb_live", raw_key, key_hash);
assert(kboot_auth::api_key_verify(raw_key[..], key_hash[..]));

var challenge: u8[>..] = [];
kboot_auth::pkce_s256_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", challenge);
assert(kboot_auth::oauth_verify_pkce_exchange("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", challenge[..], "S256"));
```

- Previous: [JWT & RBAC](kboot-auth-jwt-rbac.html) · Example: [examples/saas_console/](../../examples/saas_console/tests/test_saas_console.k.html)
