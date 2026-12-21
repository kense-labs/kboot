# Chapter 11 · Hardened JWT Parsing, TOTP Replay Fencing, JWKS & TLS 1.3 Rotation

Most real-world authentication compromises happen *around* cryptographic primitives rather than inside them: two's-complement integer underflow on `nbf` claims, duplicate JSON keys parsed differently by gateway vs backend, 90-second TOTP replay windows, stale CDN caches resurrecting revoked JWKS keys, or torn PEM certificate reads during live TLS rotation. This chapter dissects the exact bit-level and protocol-level guards in `kboot-auth` and KBoot's Pure-K TLS 1.3 stack.

---

## 11.1 Bit-Level Underflow & Five Post-Signature Attacks in `jwt_verify_hs256_strict`

In `packages/kboot-auth/kboot_auth.k:622-688`, `kboot_auth::jwt_verify_hs256_strict` hardens JSON claim parsing immediately after constant-time HMAC verification:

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

**Why check #6 matters at the ALU bit level**:
On two's-complement hardware (`x86-64`/`ARM64`), `I64_MIN_VAL` has exact bit pattern `0x8000_0000_0000_0000` (`-9,223,372,036,854,775,808`). If an attacker crafts a token with `"nbf": -9223372036854775808` and the server computes `nbf_val - 60` without checking, wrapping subtraction flips the sign bit to `0x7FFF_FFFF_FFFF_FFC4` (`+9,223,372,036,854,775,748`, year 292 billion!), turning a past timestamp into a bizarre wraparound condition (or triggering a panic/UB in debug/C builds). Guarding `nbf_val > I64_MIN_VAL + lw` before subtraction eliminates wraparound cleanly.

| Attack Class | Naive Verifier Bug | `jwt_verify_hs256_strict` Defense |
| :--- | :--- | :--- |
| **Algorithm confusion** | Accepts `alg: "none"` or `HS256` with public key | Pins exact algorithm per key (`HS256` vs `ES256`/`EdDSA`) |
| **Duplicate claim smuggling** | `{"exp":1000,"exp":9999999999}` parsed first-wins vs last-wins | Rejects any duplicate `exp`/`nbf`/`iss`/`aud` |
| **Unicode escape bypass** | `{"\u0065xp": 1000}` slips past raw key match | Rejects any claim key containing `\` |
| **`nbf` ALU underflow** | `I64_MIN_VAL - lw` wraps to `+2^63 - lw` | Pre-checks `nbf_val > I64_MIN_VAL + lw` |
| **Missing `exp`** | Accepts immortal never-expiring JWTs | `!has_exp` unconditionally rejects token |

---

## 11.2 RFC 6238 HOTP Bit Truncation, TOTP Replay Fencing (`TotpReplayGuard.tla`) & Recovery Codes

RFC 6238 TOTP computes `step = floor(unix_sec / period)` (30s) and feeds the 8-byte big-endian `step` into `HMAC-SHA1(secret, step)` (20 bytes), then performs **RFC 4226 Dynamic Truncation**:
1. Extract 4-bit offset from the low nibble of byte 19: `off = digest[19] & 0x0F` (`0..15`).
2. Read 4 big-endian bytes at `digest[off..off+4]`, clear the MSB sign bit (`& 0x7FFFFFFF` to avoid signed-modulo ambiguity across CPU architectures), and compute `code = val % 1_000_000`.

Standard verifiers accept any code in `[base_step - skew, base_step + skew]` (90 seconds for `skew = 1`), enabling immediate phishing replay. `kboot_auth::totp_verify_fenced` (`kboot_auth.k:2056-2085`) closes same-window replay while scanning all slots in constant time:

```k
let base_step = unix_sec / period;
var matched_step: i64 = -1;
var delta = -skew;
while delta <= skew {
    let s = base_step + delta;
    if s >= 0 && s > last_used_step {             // Strictly monotonic step fence!
        let expected = otp::hotp(secret_raw, s as u64, digits, otp::ALGO_SHA1);
        if expected >= 0 {
            var exp_buf: u8[>..] = [];
            otp::format_code(expected, digits, exp_buf);
            if ct_eq(exp_buf[..], code) && matched_step < 0 {
                matched_step = s;
            }
        }
    }
    delta += 1;
}
if matched_step > last_used_step {
    last_used_step = matched_step;                // Persist with SQL: WHERE user_id = ? AND last_used_step < ?
    return true;
}
return false;
```

For lost devices, `kboot_auth::recovery_codes_generate` (`kboot_auth.k:2089`) emits `XXXX-XXXX` codes from an unambiguous 32-char Crockford-like alphabet (`ABCDEFGHJKLMNPQRSTUVWXYZ23456789`), stores **only** SHA-256 hex digests, and `kboot_auth::recovery_code_consume` (`kboot_auth.k:2112`) flips a permanent bit in `used_mask: u64` (`TotpReplayGuard.tla`: 736 large states PASS).

---

## 11.3 Sticky JWKS Tombstones (`JwksKeyRotation.tla`)

`kboot_auth::JwksKeyRing` (`kboot_auth.k:1569`) guards asymmetric OIDC (`ES256` ECDSA P-256 and `EdDSA` Ed25519) with two invariants:
- **Pinned algorithm**: Every `JwksKeyEntry` stores its exact `keyAlg`; tokens with mismatched `alg` fail before verification (`NoStaleOrAlgConfusionAccept`).
- **Sticky revocation tombstones**: Revoking a compromised `kid` sets `revoked = true` permanently. Even when a scheduled `jwks_refresh_json` hits a stale CDN edge node returning the revoked `kid`, the tombstone blocks resurrection (`NoRevokedKeyResurrection`).

---

## 11.4 Pure-K RFC 8446 TLS 1.3 Record Framing & Double-Buffered Cert Rotation (`TlsCertRotation.tla`)

On the wire, RFC 8446 TLS 1.3 encapsulates every encrypted application chunk inside a **5-byte record header** + max **16 KiB (`16,384 B`) ciphertext** + **16-byte AEAD authentication tag**:

```
┌────────────┬──────────────────┬──────────────────┬───────────────────────────┬────────────┐
│ 0x17 (App) │ 0x03 0x03 (TLS)  │ be16(len<=16640) │ AEAD(plaintext || type)   │ 16B Tag    │
└────────────┴──────────────────┴──────────────────┴───────────────────────────┴────────────┘
```

ChaCha20-Poly1305 relies purely on 32-bit ARX (Add-Rotate-XOR) ALU instructions, running in strict constant time with zero S-box cache-timing side channels even on CPUs without AES-NI hardware acceleration.

For zero-downtime certificate renewal, `TlsCertStore` avoids writer locks on hot multi-core handshakes via **lock-free double buffering**:
1. Two independent slots (`slot 0`, `slot 1`) plus an atomic `active_slot` index and monotonic `tls_gen`.
2. Reload parses the new PEM chain and verifies leaf-key correspondence entirely inside the **inactive** slot (`1 - active_slot`).
3. Only after full validation does `active_slot` flip with a Release atomic store (`atomic_store_i64`)—new handshakes Acquire the new slot immediately while in-flight handshakes finish cleanly on the old slot with zero torn PEM reads (`TlsCertRotation.tla`).

---

Next: **[Chapter 12 · 4-Layer DDD, Compile-Time CQRS, `Money`, CAS & Transactional Outbox →](ch12-ddd-cqrs-cas-outbox.md)**
