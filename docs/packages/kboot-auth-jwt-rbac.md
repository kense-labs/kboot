# `kboot-auth`: Zero-Downtime JWT Rotation (`JwtKeyRing`) & RBAC / ResourceAcl

> **Source**: `packages/kboot-auth/kboot_auth.k` (L519–L804, L960–L1214)  
> **Role**: Strict HS256 JWT verification (`exp`, `iss`, `aud`, `leeway`), multi-`kid` `JwtKeyRing` key rotation & instant revocation, and multi-actor (`Human` / `Agent` / `Machine`) RBAC + `ResourceAcl`.

## 1. JWT & `JwtKeyRing` (`root struct`) Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `jwt_sign_hs256` / `jwt_sign_hs256_kid` | `jwt_sign_hs256_kid(payload, kid, secret, out&) -> bool` | Emits HS256 JWT with `kid` header for rotation |
| `jwt_verify_hs256_strict` | `jwt_verify_hs256_strict(tok, secret, now_s, iss, aud, leeway, out&) -> bool` | Constant-time signature check + `exp`/`nbf`/`iss`/`aud` enforcement |
| `ring.add` / `ring.revoke` | `add(ring, kid, secret) -> JwtKeyRing&` | Register active keys and revoke retired `kid`s instantly |
| `ring.verify_hs256` | `verify_hs256(ring, tok, now_s, iss, aud, leeway, out&) -> bool` | Looks up `kid` and verifies strictly |
| `ed25519_keygen` / `jwt_sign_eddsa` / `jwt_verify_eddsa` | Pure-K RFC 8032 / 8037 `EdDSA` | Asymmetric Ed25519 JWT signing & strict verification |
| `es256_keygen` / `jwt_sign_es256` / `jwt_verify_es256` | Pure-K ECDSA P-256 `ES256` | Asymmetric ES256 JWT signing & strict verification |
| `jwks_add_es256` / `jwks_add_ed25519` / `jwks_export_json` / `jwks_refresh_json` / `jwks_revoke` / `jwt_verify_jwks` | Multi-alg OIDC `JwksKeyRing` | RFC 7517/8037 JWKS JSON sync with TTL freshness, sticky revocation tombstones & per-key alg pinning (`JwksKeyRotation.tla`) |

## 2. RBAC & `ResourceAcl` Reference

`Principal` carries `kind: PrincipalKind` (`Anonymous`/`Human`/`Agent`/`Machine`), `email`, `role` (`owner(40) > admin(30) > member(20) > viewer(10)`), `agent_name`, `owner_email`, `workspace_id`.

| API | Purpose |
| :--- | :--- |
| `role_rank`, `role_at_least`, `p.has_role(min)` | Hierarchical role checks |
| `scopes_allow(granted_csv, required)` | OAuth / API-key scope checking |
| `can_access`, `p.can_read`, `p.can_act`, `p.can_share`, `p.can_admin` | Evaluates workspace isolation, ownership, visibility, and explicit `GrantEntry` rows |
| `p.authorize(res, grants, right) -> DomainError` | Returns `ok_err()` or HTTP `403` `err_forbidden` |

- Previous: [Pure-K Crypto](kboot-auth.html) · Next: [API Keys & PKCE](kboot-auth-apikey-pkce.html)
