# Chapter 9 · Branch Prediction, `checkfree fn` & 128B LUT Validation (`95.24M ops/s`)

Input validation runs on every external request. Conventional frameworks validate emails, slugs, and UUIDs with regular expressions or long chains of `if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || ...` range branches. On real user inputs where characters jump unpredictably between letters, digits, dots, and hyphens, **CPU branch mispredictions flush 15–20 pipeline stages (~5–7 ns each)**. This chapter explains how KBoot combines a **2-cache-line 128-byte bitmask LUT** with compiler-proven `checkfree fn` to hit **`95.24M ops/s`** (`1.18x` faster than hand-tuned Rust) and `11.20M ops/s` zero-macro JSON round-trips (`1.43x` faster than `serde_json`).

---

## 9.1 Why `VAL_ASCII_MASK: u8[128]` Beats Multi-Branch Character Checks

Consider classifying one byte `c` as an email local-part character (`a-z`, `A-Z`, `0-9`, `.`, `_`, `-`, `+`, `%`):
- **Branch-chain approach**: 4–8 range comparisons (`CMP` + `JB`/`JA`) per byte. On mixed alphanumeric/punctuation inputs, the CPU's TAGE branch predictor mispredicts repeatedly, stalling out-of-order execution.
- **2-Cache-Line LUT (`packages/kboot-validation/kboot_validation.k:265-274`)**:
  ```k
  // Entire table = 128 bytes = EXACTLY TWO 64-byte L1d cache lines!
  // bit0 (1) = slug (a-z0-9)
  // bit1 (2) = alphanum (a-zA-Z0-9)
  // bit2 (4) = email_local_extra (._-+%)
  // bit3 (8) = hex (0-9a-fA-F)
  let VAL_ASCII_MASK: u8[128] = [ ... ];
  ```
  Classifying `c` compiles to **one L1d byte load (`LDRB`) + one bitwise `TST`/`AND`**—data-dependent, zero mispredicted character-class branches, and permanently pinned in L1d (128 bytes out of 64 KiB = 0.2% of L1d!).

<!-- KB_LAB:lut_validate -->

---

## 9.2 How `checkfree fn` Strips Hardware Bounds-Check Branches

Even with a LUT, safe languages normally emit an implicit bounds-check branch (`CMP c, 128; JAE panic_oob`) on every `VAL_ASCII_MASK[c]` and `s[i]` inside the loop—adding two extra branches per byte!

Look at `kboot_validation::is_valid_email_trimmed` (`kboot_validation.k:276-327`):

```k
checkfree fn is_valid_email_trimmed(s: const u8[:]) -> bool {
    let n = s.len;
    guard n >= 3 && n <= 254 else { return false; }
    var at: i64 = -1;
    var dot_after_at = false;
    var prev_dot = false;
    var label_len: i64 = 0;
    var label_has_alpha = false;
    for i in 0..n {
        let c = s[i];                               // Loop range 0..n proves 0 <= i < s.len!
        guard c > 32 && c < 127 else { return false; } // Proves 33 <= c <= 126 < 128!
        if c == '@' {
            if at >= 0 || i == 0 || i == n - 1 || i > 64 || prev_dot { return false; }
            at = i; prev_dot = false; label_len = 0; label_has_alpha = false;
            continue;
        }
        let m = VAL_ASCII_MASK[c as i64];           // PROVEN IN-BOUNDS: 0 bounds-check branches emitted!
        if at < 0 {
            if (m & 6) == 0 { return false; }       // bit1 | bit2
            if c == '.' {
                if i == 0 || prev_dot { return false; }
                prev_dot = true;
            } else { prev_dot = false; }
        } else {
            // Domain labels <= 63B, no leading/trailing '-', TLD >= 2 chars with alpha
            ...
        }
    }
    return at > 0 && dot_after_at && label_len >= 2 && label_has_alpha && (n - at - 1) <= 253;
}
```

The `checkfree fn` qualifier is a **compiler contract**: if the compiler cannot mathematically prove every array index inside the function is in bounds, **compilation fails**. Every `s[i]` and `VAL_ASCII_MASK[c as i64]` compiles to raw pointer indexing with zero panic branches and strict O(N) ReDoS-free execution.

---

## 9.3 Three-State `Patch<T>` & Zero-Macro `fields<T>` JSON Codec (`11.20M ops/s`)

1. **Three-State `Patch<T>` (`kboot_validation.k:32`)**:
   ```k
   enum Patch<T> {
       Missing,    // Absent in JSON -> leave DB column untouched
       Null,       // Explicit `null` in JSON -> set DB column to SQL NULL
       Value(T),   // Typed value -> validate and update
   }
   ```
   Prevents partial `PATCH` payloads from either wiping omitted columns or making nullable fields un-clearable.
2. **Single-Pass `fields<T>` JSON Codec**: Instead of deserializing into an intermediate heap DOM (`serde_json::Value` / `JsonNode`) and walking it a second time for validation, `kboot_http::bind_and_validate` unrolls `const for <FieldName, Accessor> in fields<T>` at compile time, streaming tokens directly into stack struct fields (`@JsonName` camelCase -> `snake_case`) and validating `@Required`/`@Email`/`@Range`/`@Uuid`/`@Slug`/`@OneOf`/`@PublicUrl` in one pass (**`11.20M ops/s`** vs Rust `serde_json` `7.82M ops/s` — **1.43x faster**).

---

## 9.4 `@PublicUrl` SSRF Defense & `@Sensitive` Log Redaction

- **`@PublicUrl`**: Rejects `localhost`, `127.0.0.0/8`, RFC 1918 (`10/8`, `172.16/12`, `192.168/16`), cloud IMDS (`169.254.169.254`), `::1`, `fc00::/7`, IPv4-mapped IPv6 (`::ffff:127.0.0.1`), and pure decimal integer IPv4 (`http://2130706433`).
- **`@Sensitive`**: Fields carrying `@Sensitive` automatically emit `"[REDACTED]"` in `to_json_redacted` and structured logs at compile time—zero runtime secret-field lists to forget.

---

Next: **[Chapter 10 · Timing Side Channels, 1-Cache-Line SHA-256, HMAC Midstate & Argon2id →](ch10-constant-time-sha256-hmac-argon2id.md)**
