// KBoot Validation — Compile-time typed input validation equivalent to
// Laravel for Rust's `#[laravel::input]`, powered by K's typed field decorators
// and `const for` specialization over `decorated<..., T>` and `fields<T>`.

namespace kboot_validation;

import std;
import json;
import kboot_ddd;

// ---------------------------------------------------------------------------
// Compile-time Field Validation Decorators
// ---------------------------------------------------------------------------

decorator Required() on field;
decorator MinLen(n: i64) on field;
decorator MaxLen(n: i64) on field;
decorator Range(min: i64, max: i64) on field;
decorator Email() on field;
decorator Slug() on field;
decorator OneOf(csv: const u8[:]) on field;
decorator PublicUrl() on field;
decorator Sensitive() on field;

// ---------------------------------------------------------------------------
// Tri-State Patch Field (Distinguishes Omitted vs Explicit Null vs Present)
// ---------------------------------------------------------------------------

enum Patch<T> {
    Missing,
    Null,
    Present { value: T },
}

fn patch_is_present<T>(p: const Patch<T>&) -> bool {
    return match p { Present _ => true, _ => false };
}

fn patch_is_null<T>(p: const Patch<T>&) -> bool {
    return match p { Null => true, _ => false };
}

fn patch_is_missing<T>(p: const Patch<T>&) -> bool {
    return match p { Missing => true, _ => false };
}

// ---------------------------------------------------------------------------
// Structured Validation Error Bag (HTTP 422 JSON)
// ---------------------------------------------------------------------------

struct FieldError {
    field: u8[..63] = "",
    rule: u8[..31] = "",
    message: u8[..191] = "",
}

root struct ValidationBag {
    errors: FieldError[>..<] = [],
}

fn bag_add(bag: ValidationBag&, field: const u8[:], rule: const u8[:], message: const u8[:]) {
    bag.errors.push(FieldError {
        field: kboot_ddd::clip(field, 63),
        rule: kboot_ddd::clip(rule, 31),
        message: kboot_ddd::clip(message, 191),
    });
}

fn bag_ok(bag: const ValidationBag&) -> bool {
    return bag.errors.len == 0;
}

fn bag_clear(bag: ValidationBag&) {
    bag.errors.clear();
}

fn bag_format_422_json(bag: const ValidationBag&, out: u8[>..]&) {
    out.append("{\"code\":422,\"message\":\"Validation failed\",\"errors\":[");
    for i in bag.errors.len {
        if i > 0 { out.push(','); }
        let e = bag.errors[i];
        out.append("{\"field\":");
        json::format_string(out, e.field[..]);
        out.append(",\"rule\":");
        json::format_string(out, e.rule[..]);
        out.append(",\"message\":");
        json::format_string(out, e.message[..]);
        out.push('}');
    }
    out.append("]}");
}

// ---------------------------------------------------------------------------
// Standalone Rule Validators (Including SSRF Public URL Guard)
// ---------------------------------------------------------------------------

fn in_csv(val: const u8[:], csv: const u8[:]) -> bool {
    var pos: i64 = 0;
    while pos <= csv.len {
        let comma = find(csv[pos..], ",");
        let end = if comma < 0 { csv.len } else { pos + comma };
        if trim(csv[pos..end]) == val { return true; }
        if comma < 0 { break; }
        pos = end + 1;
    }
    return false;
}

fn ascii_lower_byte(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + 32 } else { c };
}

fn starts_with_fold(s: const u8[:], prefix_lower: const u8[:]) -> bool {
    if s.len < prefix_lower.len { return false; }
    for i in prefix_lower.len {
        if ascii_lower_byte(s[i]) != prefix_lower[i] { return false; }
    }
    return true;
}

fn parse_ipv4_octets(host: const u8[:], octs: i64[4]&) -> bool {
    var pos: i64 = 0;
    var count: i64 = 0;
    while count < 4 {
        if pos >= host.len { return false; }
        let dot = find(host[pos..], ".");
        let end = if dot < 0 { host.len } else { pos + dot };
        if count < 3 && dot < 0 { return false; }
        if count == 3 && dot >= 0 { return false; }
        let seg = host[pos..end];
        if seg.len == 0 || seg.len > 4 { return false; }
        // Reject octal-prefixed IPv4 segments (e.g. 0177.0.0.1)
        if seg.len > 1 && seg[0] == '0' { return false; }
        var val: i64 = 0;
        for c in seg {
            if c < '0' || c > '9' { return false; }
            val = val * 10 + (c - '0');
        }
        if val < 0 || val > 255 { return false; }
        octs[count] = val;
        count += 1;
        pos = end + 1;
    }
    return true;
}

fn looks_like_obfuscated_ip(host: const u8[:]) -> bool {
    // Reject purely numeric or hex-prefixed hostnames (e.g. 2130706433, 0x7f000001, 0177.0.0.1)
    if starts_with(host, "0x") { return true; }
    var all_num_or_dot = true;
    var has_leading_zero = false;
    var at_seg_start = true;
    for i in host.len {
        let c = host[i];
        if c == '.' {
            at_seg_start = true;
            continue;
        }
        if at_seg_start && c == '0' && i + 1 < host.len && host[i + 1] != '.' {
            has_leading_zero = true;
        }
        at_seg_start = false;
        let is_hex_or_digit = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || c == 'x';
        if !is_hex_or_digit {
            all_num_or_dot = false;
            break;
        }
    }
    if all_num_or_dot && has_leading_zero { return true; }
    // Pure integer IPv4 (no dots, all digits)
    var all_digits = true;
    for c in host {
        if c < '0' || c > '9' { all_digits = false; break; }
    }
    return all_digits;
}

// Hardened SSRF URL guard: allows only http(s):// with public DNS/IPv4 hosts.
// Rejects case-mixed schemes/hosts, userinfo (@), ?/# authority confusion, trailing dots,
// IPv6 brackets, octal/hex/decimal IP obfuscations, loopback, link-local, CGNAT, RFC1918,
// benchmark (198.18.0.0/15), and multicast/reserved (>=224.0.0.0).
fn is_safe_public_url(raw: const u8[:]) -> bool {
    let s = trim(raw);
    let rest = if starts_with_fold(s, "https://") { s[8..] }
               else if starts_with_fold(s, "http://") { s[7..] }
               else { return false; };

    if rest.len == 0 { return false; }
    // Authority ends at the earliest of '/', '?', '#'
    var auth_end: i64 = rest.len;
    for i in rest.len {
        let c = rest[i];
        if c == '/' || c == '?' || c == '#' { auth_end = i; break; }
        if c <= 32 || c >= 127 { return false; }
    }
    let authority = rest[..auth_end];
    if authority.len == 0 || find(authority, "@") >= 0 { return false; }

    // Reject IPv6 brackets and extract host before optional :port
    if authority[0] == '[' { return false; }
    let colon = find(authority, ":");
    let raw_host = if colon < 0 { authority } else { authority[..colon] };
    if raw_host.len == 0 || raw_host.len > 253 { return false; }
    if colon >= 0 {
        let port_s = authority[colon + 1..];
        let pv, okp = parse_int(port_s, 10);
        if !okp || pv < 1 || pv > 65535 { return false; }
    }

    // Fast path: check if raw_host is already valid lowercase ASCII with no trailing dot
    var needs_norm = raw_host[raw_host.len - 1] == '.';
    for c in raw_host {
        if c >= 'A' && c <= 'Z' {
            needs_norm = true;
        } else {
            let valid_ch = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.';
            if !valid_ch { return false; }
        }
    }
    if raw_host[0] == '.' { return false; }

    var hbuf: u8[254] = [0; 254];
    var hlen = raw_host.len;
    if needs_norm {
        for i in hlen { hbuf[i] = ascii_lower_byte(raw_host[i]); }
        while hlen > 0 && hbuf[hlen - 1] == '.' { hlen -= 1; }
        if hlen == 0 || hbuf[0] == '.' { return false; }
    }
    let host = if needs_norm { hbuf[..hlen] } else { raw_host };

    if host == "localhost" || ends_with(host, ".localhost") ||
       ends_with(host, ".local") || ends_with(host, ".internal") ||
       ends_with(host, ".home.arpa") {
        return false;
    }
    if looks_like_obfuscated_ip(host) { return false; }

    var octs: i64[4] = [0; 4];
    if parse_ipv4_octets(host, octs) {
        let a = octs[0];
        let b = octs[1];
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false; }
        if a == 100 && b >= 64 && b <= 127 { return false; } // RFC 6598 CGNAT
        if a == 169 && b == 254 { return false; }            // Link-local / cloud metadata
        if a == 172 && b >= 16 && b <= 31 { return false; }  // RFC 1918
        if a == 192 && b == 168 { return false; }            // RFC 1918
        if a == 198 && (b == 18 || b == 19) { return false; }// Benchmark
        return true;
    }

    return find(host, ".") > 0 && find(host, "..") < 0;
}

// ---------------------------------------------------------------------------
// Compile-Time Generic Struct Validation (`validate<T>`) & Safe Redacted Dump
// ---------------------------------------------------------------------------

fn validate<T>(input: const T&, bag: ValidationBag&) -> bool {
    let start_errs = bag.errors.len;

    const for <Name, A, M> in decorated<Required, T> {
        let v = trim(input.A[..]);
        if v.len == 0 {
            bag_add(bag, Name, "required", str(Name, " is required"));
        }
    }
    const for <Name, A, M> in decorated<MinLen, T> {
        let v = trim(input.A[..]);
        if v.len > 0 && v.len < M.n {
            bag_add(bag, Name, "min_len", str(Name, " must be at least ", M.n, " characters"));
        }
    }
    const for <Name, A, M> in decorated<MaxLen, T> {
        let v = input.A[..];
        if v.len > M.n {
            bag_add(bag, Name, "max_len", str(Name, " must be at most ", M.n, " characters"));
        }
    }
    const for <Name, A, M> in decorated<Range, T> {
        let v: i64 = input.A;
        if v < M.min || v > M.max {
            bag_add(bag, Name, "range", str(Name, " must be between ", M.min, " and ", M.max));
        }
    }
    const for <Name, A, M> in decorated<Email, T> {
        let v = trim(input.A[..]);
        if v.len > 0 {
            let _, ok = kboot_ddd::email_parse(v);
            if !ok {
                bag_add(bag, Name, "email", str(Name, " must be a valid email address"));
            }
        }
    }
    const for <Name, A, M> in decorated<Slug, T> {
        let v = trim(input.A[..]);
        if v.len > 0 {
            let _, ok = kboot_ddd::slug_parse(v);
            if !ok {
                bag_add(bag, Name, "slug", str(Name, " must be a valid slug"));
            }
        }
    }
    const for <Name, A, M> in decorated<OneOf, T> {
        let v = trim(input.A[..]);
        if v.len > 0 && !in_csv(v, M.csv) {
            bag_add(bag, Name, "one_of", str(Name, " must be one of: ", M.csv));
        }
    }
    const for <Name, A, M> in decorated<PublicUrl, T> {
        let v = trim(input.A[..]);
        if v.len > 0 && !is_safe_public_url(v) {
            bag_add(bag, Name, "public_url", str(Name, " must be a public http(s) URL"));
        }
    }

    return bag.errors.len == start_errs;
}

// Compile-time helper: returns true if field `fname` of struct T carries `@Sensitive`.
fn is_sensitive_field<T>(fname: const u8[:]) -> bool {
    const for <Name, A, M> in decorated<Sensitive, T> {
        if Name == fname { return true; }
    }
    return false;
}

// Safe debug JSON formatter that automatically redacts every `@Sensitive` field.
fn format_safe_json<T>(input: const T&, out: u8[>..]&) {
    out.push('{');
    var first = true;
    const for <Name, A> in fields<T> {
        if !first { out.push(','); }
        first = false;
        json::format_key(out, Name);
        if is_sensitive_field<T>(Name) {
            json::format_string(out, "[REDACTED]");
        } else {
            var tmp: u8[>..] = [];
            format(tmp, input.A);
            json::format_string(out, tmp[..]);
        }
    }
    out.push('}');
}
