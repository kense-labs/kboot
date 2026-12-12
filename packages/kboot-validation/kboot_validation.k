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

// Guard URLs against SSRF: allows only http:// or https:// with public non-loopback/non-RFC1918 hosts.
fn is_safe_public_url(raw: const u8[:]) -> bool {
    let s = trim(raw);
    let rest = if starts_with(s, "https://") { s[8..] }
               else if starts_with(s, "http://") { s[7..] }
               else { return false; };

    if rest.len == 0 { return false; }
    let slash = find(rest, "/");
    var authority = if slash < 0 { rest } else { rest[..slash] };
    // Reject userinfo (`user:pass@host`)
    if find(authority, "@") >= 0 { return false; }
    // Strip port
    let colon = find(authority, ":");
    var host = if colon < 0 { authority } else { authority[..colon] };
    if host.len == 0 { return false; }

    // Reject IPv6 brackets, localhost, .local, .internal, loopback & RFC1918 IPv4 prefixes
    if starts_with(host, "[") { return false; }
    if host == "localhost" || ends_with(host, ".localhost") ||
       ends_with(host, ".local") || ends_with(host, ".internal") {
        return false;
    }
    if starts_with(host, "127.") || starts_with(host, "10.") ||
       starts_with(host, "169.254.") || starts_with(host, "0.") ||
       starts_with(host, "192.168.") {
        return false;
    }
    // 172.16.0.0/12
    if starts_with(host, "172.") {
        let dot2 = find(host[4..], ".");
        if dot2 > 0 {
            let oct2, ok = parse_int(host[4..4 + dot2], 10);
            if ok && oct2 >= 16 && oct2 <= 31 { return false; }
        }
    }
    return find(host, ".") > 0;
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
