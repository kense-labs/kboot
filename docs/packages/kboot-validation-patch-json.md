# `kboot-validation`: Three-State `Patch<T>`, Zero-Macro JSON & JSON Schema

> **Source**: `packages/kboot-validation/kboot_validation.k` (L32–L50, L166–L180, L648–L1120)  
> **Role**: Eliminates partial-update ambiguity with `kboot_validation::Patch<T>` (`Missing` / `Null` / `Present { value }`) and provides compile-time JSON, URL-encoded form, and JSON Schema codecs.

## 1. Three-State `kboot_validation::Patch<T>`

> **Reminder**: Bare `Patch` from `kboot.prelude` is the HTTP route decorator `@Patch`. Always write `kboot_validation::Patch<T>` for partial-update fields!

```k
enum Patch<T> {
    Missing,              // Field omitted -> keep existing DB value
    Null,                 // Explicit JSON null -> clear or reject
    Present { value: T }, // Concrete update -> access via `v.value`
}
```

Helpers: `p.is_missing()`, `p.is_null()`, `p.is_present()`, `p.unwrap_or(fallback)`, `p.if_present() { v => ... }`.

```k
match webhook_patch {
    Missing => {},
    Null => { tenant.webhook_url = ""; },
    Present u => {
        if !kboot_validation::is_safe_public_url(u.value[..]) {
            return kboot_ddd::err_validation("webhook_url", "SSRF blocked");
        }
        tenant.webhook_url = u.value;
    },
}
```

## 2. Zero-Reflection JSON, Form & Schema Codecs

| Function | Signature | Behavior |
| :--- | :--- | :--- |
| `to_json<T>` / `from_json<T>` | `from_json<T>(src, target&) -> bool` | Respects `@JsonName` & `@JsonIgnore`; validates strict UTF-8 and integer bounds |
| `from_urlencoded_checked<T>` | `from_urlencoded_checked<T>(src, target&) -> i64, bool` | Decodes query strings & HTML form posts into typed structs |
| `json_schema<T>` | `json_schema<T>(sample, out&)` | Emits JSON Schema Draft-2020-12 from struct types & decorators |

- Previous: [13 Decorators & ValidationBag](kboot-validation.html) · Next: [@Sensitive & SSRF Defense](kboot-validation-security.html)
