# Chapter 11 · Hardened JWT Parsing, TOTP Replay Fencing, JWKS & TLS 1.3 Rotation

Most real-world authentication compromises happen *around* cryptographic primitives rather than inside them: integer underflow on `nbf` claims, duplicate JSON keys parsed differently by gateway vs backend, 90-second TOTP replay windows, stale CDN caches resurrecting revoked JWKS keys, or torn PEM certificate reads during TLS rotation. This chapter dissects how `kboot-auth` and KBoot's Pure-K TLS 1.3 stack close every one of these holes.

---

## 11.1 Five Post-Signature Attacks Blocked by `jwt_verify_hs256_strict`

In `packages/kboot-auth/kboot_auth.k:622-688`, `kboot_auth::jwt_verify_hs256_strict` hardens JSON claim parsing immediately after constant-time signature verification:

```k
json::each_member(pr) { key =>
    if find(key, "\\") >= 0 {
        claim_bad = true;                                    // 1. Rejects unicode-escaped keys ("\u0065xp")
        json::skip(pr);
    } else if key == "exp" {
        if has_exp { claim_bad = true; }                     // 2. Rejects duplicate "exp" key smuggling
        exp_val = json::read_int(pr);
        has_exp = true;
    } else if key == "nbf" {
        if has_nbf { claim_bad = true; }                     // 3. Rejects duplicate "nbf"
        nbf_val = json::read_int(pr);
        has_nbf = true;
    } ...
}
let lw = clamp(leeway_sec, 0, 86400);                        // 4. Bounds skew leeway <= 24h
let expired = !has_exp || (now_sec - lw >= exp_val);         // 5. Mandatory `exp` (no immortal tokens)
let not_yet = has_nbf && nbf_val > (kboot_ddd::I64_MIN_VAL + lw)
                      && (now_sec < nbf_val - lw);           // 6. Prevents two's-complement i64 underflow!
```

Notice check #6: on two's-complement hardware (`x86-64`/`ARM64`), subtracting `lw = 60` from a malicious `nbf = -9223372036854775808` (`I64_MIN_VAL`) wraps around to `+9223372036854775748`! Guarding `nbf_val > I64_MIN_VAL + lw` prevents signed integer wraparound from turning an invalid future/past timestamp into an accepted token.

---

## 11.2 RFC 6238 TOTP Replay Fencing (`TotpReplayGuard.tla`) & Recovery Codes

Standard RFC 6238 accepts any 6-digit code in `[base_step - skew, base_step + skew]` (90 seconds when `skew = 1, period = 30`), permitting an attacker who intercepts a code via phishing to replay it seconds later.

`kboot_auth::totp_verify_fenced` (`kboot_auth.k:2056-2085`) enforces strict monotonic step progression while scanning all skew slots in constant time:
- Skips every time step `s <= last_used_step`.
- Evaluates every remaining slot via `ct_eq` without early exit so response timing never leaks which skew offset matched.
- Advances `last_used_step = matched_step` atomically on acceptance (persist via `UPDATE mfa_devices SET last_used_step = ? WHERE user_id = ? AND last_used_step < ?` to defeat concurrent login races).
- Recovery codes (`kboot_auth::recovery_codes_generate` / `recovery_code_consume`, `kboot_auth.k:2089-2125`) use an unambiguous 32-char Crockford-like alphabet (`XXXX-XXXX`), persist **only** SHA-256 hex digests, and consume slots permanently via a 64-bit `used_mask: u64` (`TotpReplayGuard.tla`: 736 large states PASS).

---

## 11.3 Sticky JWKS Tombstones (`JwksKeyRotation.tla`)

Asymmetric OIDC deployments (`ES256` ECDSA P-256 and `EdDSA` Ed25519) face two operational attacks:
1. **Algorithm confusion**: Pinning `keyAlg` per `JwksKeyEntry` inside `kboot_auth::JwksKeyRing` (`kboot_auth.k:1569`) rejects any token whose header `alg` differs from the key's registered algorithm.
2. **Stale CDN resurrection**: When a compromised `kid` is revoked, `JwksKeyRing` writes a **sticky `revoked = true` tombstone**. Even if a subsequent scheduled `jwks_refresh_json` fetches an outdated JSON document from a lagging CDN edge node still listing the revoked `kid`, the tombstone prevents the key from ever re-entering `active` (`NoRevokedKeyResurrection`, `NoStaleOrAlgConfusionAccept`).

---

## 11.4 Pure-K RFC 8446 TLS 1.3 Framing & Double-Buffered Cert Rotation (`TlsCertRotation.tla`)

At the network/hardware boundary, RFC 8446 TLS 1.3 splits streams into **16 KiB (`16,384 B`) max plaintext records** encrypted with AEAD (AES-128-GCM / ChaCha20-Poly1305, where ChaCha20's ARX add-rotate-xor instructions run in constant time without AES lookup tables even on CPUs lacking AES-NI).

Rotating TLS certificates under live traffic introduces a read/write race: overwriting an active certificate buffer in place causes concurrent handshakes to read half-old, half-new PEM bytes (torn read) or fail completely if certbot wrote a truncated file.

`TlsCertStore` solves this with **lock-free double buffering**:
- Maintains two independent certificate/key slots (`slot 0` and `slot 1`) plus an atomic `active_slot` index and monotonic `tls_gen`.
- Reloading parses the new PEM chain and verifies leaf-public-key / private-key match entirely inside the **inactive** slot.
- Only after 100% validation succeeds does `active_slot` flip atomically (`atomic_store_i64` Release) and `tls_gen` increment. In-flight handshakes finish cleanly on the old slot while new handshakes immediately pick up the new certificate with zero reader lock contention (`TlsCertRotation.tla`).

---

Next: **[Chapter 12 · 4-Layer DDD, Compile-Time CQRS, `Money`, CAS & Transactional Outbox →](ch12-ddd-cqrs-cas-outbox.md)**
