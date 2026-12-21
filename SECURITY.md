# Security Policy

## Supported Versions

| Version | Status | Security Fixes |
| :--- | :--- | :--- |
| `v1.2.x` / `main` | Active GA Candidate | Yes |
| `v1.1.x` | Maintenance | Critical only |
| `< v1.1.0` | End of Life | No |

## Reporting a Vulnerability

Please **do not** open public GitHub issues for suspected security vulnerabilities.

- Report confidentially to the Kense Security Team (`security@kense.ai`) or via GitHub Private Security Advisories on `kense-labs/kboot`.
- Include reproduction steps, affected package(s) (`packages/kboot-*`), and K toolchain version (`k --version`).
- Target response SLA: **24 hours** acknowledgment, **72 hours** triage & severity classification, coordinated disclosure upon patch release.

## Cryptographic & Protocol Assurance Scope

KBoot ships **100% Pure-K** implementations (`make pure-k-check` enforces `0` `.c`/`.h`/`.cpp` files under `packages/`) with formal and automated verification across security boundaries:

- **Cryptography (`kboot-auth` & K stdlib `crypto`/`tls`)**:
  - Constant-time comparison (`checkfree fn ct_eq`), OWASP #1 RFC 9106 Argon2id PHC (`password_hash_argon2id` + zero-downtime `password_verify_auto`), RFC 6238 TOTP MFA with monotonic step replay fencing (`specs/tla/TotpReplayGuard.tla`) & SHA-256 single-use recovery codes, SHA-256, HMAC-SHA256, PBKDF2-SHA256
  - Pure-K RFC 1952 HTTP Gzip negotiation & 16 MiB zip-bomb capped decompression (`gzip_decompress_safe`)
  - Asymmetric JWT signing & verification: `ES256` (ECDSA P-256) and `EdDSA` (Ed25519, RFC 8032/8037)
  - Multi-algorithm OIDC JWKS ring with strict per-key `alg` pinning (immune to `alg:none` and algorithm confusion) and sticky revocation tombstones (`specs/tla/JwksKeyRotation.tla`)
  - Pure-K RFC 8446 TLS 1.3 + mTLS with double-buffered zero-downtime certificate rotation (`specs/tla/TlsCertRotation.tla`)
- **Database Transport (`kboot-orm`)**:
  - PostgreSQL v3 SCRAM-SHA-256 mutual authentication + `FORCE ROW LEVEL SECURITY` session fencing (`specs/tla/TenantPoolIsolation.tla`)
  - PostgreSQL `SSLRequest` + TLS 1.3 fail-closed negotiation under `PG_SSL_REQUIRE` (`specs/tla/PgTlsHandshake.tla`)
- **Continuous Verification**:
  - **34 TLA+ / TLC 2.19 formal specs** (`make verify` & `make verify-large`)
  - Adversarial protocol fuzzing (`make test-fuzz`) & sustained Keep-Alive/Gzip/in-flight drain soak (`make test-soak`)
  - Automated architecture & naming gate (`./build/kboot audit`) executed locally via KAct CI (`make ci-kact`).
