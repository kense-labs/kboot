# `kboot-validation`: 13 Compile-Time Decorators, 128B LUT & `ValidationBag`

> **Package**: `packages/kboot-validation/kboot_validation.k` (1,120 LOC, 100% Pure K)  
> **Role**: Zero-reflection, regex-free (ReDoS-proof) DTO validation powered by compile-time `fields<T>` and 128-byte ASCII lookup tables, collecting all field errors into HTTP `422` JSON.

## 1. The 13 Field Decorators

`@Required`, `@MinLen(n)`, `@MaxLen(n)`, `@Range(min, max)`, `@Email`, `@Slug`, `@Uuid`, `@AlphaNum`, `@OneOf("a,b,c")`, `@PublicUrl`, `@Sensitive`, `@JsonName("camelCase")`, `@JsonIgnore`.

## 2. `ValidationBag` (`root struct`) API Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `validate<T>` / `bag.validate_dto` | `validate<T>(input, bag&) -> bool` | Evaluates every field decorator and collects all errors |
| `bind_validate_json<T>` | `bind_validate_json<T>(src, target&, bag&) -> bool` | Parses JSON and validates all decorators in one step |
| `bag.check` / `bag.add` | `check(bag, cond, field, rule, msg) -> ValidationBag&` | Append cross-field invariants (e.g. `discount <= total`) |
| `bag.check_required` / `check_min_len` / `check_max_len` / `check_range` / `check_email` / `check_slug` / `check_public_url` | Imperative fluent checks | Chain directly on `ValidationBag&` |
| `bag.ok()` / `bag.clear()` / `bag.to_error()` | Status & error conversion | Converts to `DomainError` (`Validation`) |
| `bag.format_422_json(out&)` | Renders structured HTTP 422 payload | `{"error":"validation_failed","fields":[...]}` |

- Next: [Three-State Patch<T> & Zero-Macro JSON](kboot-validation-patch-json.html) · [@Sensitive & SSRF Defense](kboot-validation-security.html)
