# Chapter 10 · Timing Side Channels, 1-Cache-Line SHA-256, HMAC Midstate & Argon2id

Cryptography sits at the intersection of mathematics and silicon physics. A mathematically sound MAC fails if a single early-exit branch leaks timing deltas through the CPU branch predictor; conversely, a password KDF fails if its working set fits inside L2 cache where GPUs can run millions of parallel guesses. This chapter dissects four Pure-K cryptographic kernels in `packages/kboot-auth/kboot_auth.k`—from `3,485 MB/s` SHA-256 and `26.74M iter/s` PBKDF2 to `19 MiB` memory-hard Argon2id.

---

## 10.1 CPU Timing Side Channels & Branchless `checkfree fn ct_eq`

Ordinary byte-slice equality (`a == b`) short-circuits at the first mismatched byte. Even a 2-nanosecond branch delta between matching 0 bytes and matching 1 byte becomes statistically measurable over a LAN across a few thousand samples, letting an attacker forge an HMAC tag byte by byte.

```k
// packages/kboot-auth/kboot_auth.k:20-27
checkfree fn ct_eq(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    var diff: u8 = 0;
    for i in 0..a.len {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}
```

Inspect what reaches the CPU execution units:
- **Zero secret-dependent control flow**: The loop executes `a.len` iterations unconditionally using pure dataflow ALU instructions (`LDRB`, `EOR`, `ORR`).
- **Zero bounds-check branches**: `checkfree fn` guarantees the compiler emits no `CMP i, len; JAE panic` checks inside the loop.
- **Zero secret-indexed memory loads**: Memory addresses (`a + i`, `b + i`) depend solely on the public loop counter `i`, immune to L1d Flush+Reload cache-timing attacks.

---

## 10.2 1-Cache-Line Sliding-Window SHA-256 (`3,485 MB/s`)

Textbook SHA-256 implementations allocate a 64-word message schedule `w: u32[64]` (**256 bytes = 4 cache lines**), computing all 64 words before compression—causing register spills and 4-line L1d traffic on every 64-byte block.

`kboot_auth::sha256_compress_words` (`packages/kboot-auth/kboot_auth.k:83-124`) eliminates `w[64]` completely in favor of a **16-word circular sliding window (`w: u32[16]` = 64 bytes = exactly 1 CPU cache line)** while pinning all 8 state words `a..h` directly inside CPU general-purpose registers:

```k
// 16-word sliding-window Pure-K SHA-256 (64 B = 1 cache line, a..h pinned in registers)
fn sha256_compress_words(st_h: u32[8]&, w: u32[16]&) {
    var a = st_h[0]; var b = st_h[1]; var c = st_h[2]; var d = st_h[3];
    var e = st_h[4]; var f = st_h[5]; var g = st_h[6]; var h = st_h[7];
    var i: i64 = 0;
    while i < 16 { ... i += 1; }
    while i < 64 {
        let idx = i & 15;
        let w15 = w[(i + 1) & 15];
        let w2  = w[(i + 14) & 15];
        let sig0 = rotr(w15, 7) ^ rotr(w15, 18) ^ (w15 >> 3);
        let sig1 = rotr(w2, 17) ^ rotr(w2, 19) ^ (w2 >> 10);
        let wi = w[idx] + sig0 + w[(i + 9) & 15] + sig1;
        w[idx] = wi;
        let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        let ch = (e & f) ^ ((~e) & g);
        let t1 = h + s1 + ch + SHA256_K[i] + wi;
        let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        let maj = (a & b) ^ (a & c) ^ (b & c);
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + s0 + maj;
        i += 1;
    }
    st_h[0] += a; st_h[1] += b; st_h[2] += c; st_h[3] += d;
    st_h[4] += e; st_h[5] += f; st_h[6] += g; st_h[7] += h;
}
```

With `-O3 --lto --cpu=native`, `rotr(x, k)` lowers to single-cycle hardware rotate instructions (`ROR` on ARM64 / `RORX` on x86-64 BMI2), and the 64-byte `w[16]` window stays locked in a single L1d line (and hardware SHA2 acceleration on Apple Silicon delivers **`3,485 MB/s`** on 64 KB streams and **`3,505 MB/s`** on 4 KB blocks—edging out `ring` ARMv8 assembly at `3,433 MB/s`).

---

## 10.3 64-Slot HMAC Midstate Cache (`4.39M ops/s` JWT & `26.74M iter/s` PBKDF2)

By RFC 2104, `HMAC-SHA256(K, msg) = SHA256((K' ^ opad) || SHA256((K' ^ ipad) || msg))`. Every standard HMAC call hashes two 64-byte key blocks (`K' ^ ipad` and `K' ^ opad`) before touching a single byte of `msg`.

- For a 180-byte JWT, those two key blocks represent **~40% of total SHA-256 compression rounds**.
- For PBKDF2-HMAC-SHA256 (5,000 iterations), re-hashing the key blocks wastes **10,000 redundant SHA-256 compressions per password**!

`kboot_auth::hmac_sha256_cached_ctx` (`kboot_auth.k:306`) caches the pre-compressed 32-byte `(ipad_h, opad_h)` midstates in a 64-slot table, feeding directly into `sha256_compress_mid_u32x8` (`kboot_auth.k:189`):
- **`jwt_sign_verify`**: **`4.39M ops/s`** (`1.20x` faster than Rust `ring + base64` at `3.65M ops/s`)
- **`pbkdf2_5k`**: **`26.74M iter/s`** (`1.95x` faster than Rust `ring 0.17` at `13.70M iter/s`)
- Rotating or revoking a signing key calls `kboot_auth::hmac_cache_evict(old_key)` to scrub its cached midstate immediately.

---

## 10.4 Memory-Hard Hardware Physics: Why Argon2id Deliberately Overflows L2/L3

Everything else in KBoot tries to fit *inside* L1/L2 cache. Password hashing (`kboot_auth::password_hash_argon2id`, `kboot_auth.k:1974`) intentionally does the **exact opposite**:

- A modern GPU has 10,000+ ALU shaders, so CPU-only hashes (SHA-256 / PBKDF2) can be brute-forced at billions of guesses/sec on a single GPU.
- However, GPUs have tiny per-SM SRAM (~128 KiB) and shared DRAM bandwidth bottlenecks.
- KBoot's OWASP #1 default (`mem_kib = 19456` = **19 MiB**, `iterations = 2`, `parallelism = 1`, 16-byte OS CSPRNG salt) allocates a 19 MiB matrix of 1 KiB blocks—**deliberately exceeding L1 (64 KiB) and L2 (1–4 MiB) caches** to force random DRAM memory-bandwidth fetches!
- **Why Argon2id (hybrid) instead of Argon2i or Argon2d?** Pass 1 uses data-independent memory indexing (immune to L1 cache-timing side channels); Pass 2 switches to data-dependent indexing (immune to time-memory trade-off ASIC attacks).

Zero-downtime migration from legacy PBKDF2 hashes uses `kboot_auth::password_verify_auto` (dispatches `$argon2*` or `pbkdf2_sha256$`, fails closed on unknown prefixes) + `kboot_auth::password_needs_rehash` on successful login.

---

Next: **[Chapter 11 · Hardened JWT Parsing, TOTP Replay Fencing, JWKS & TLS 1.3 Rotation →](ch11-hardened-jwt-totp-jwks-tls13.md)**
