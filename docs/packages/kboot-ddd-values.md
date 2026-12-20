# `kboot-ddd`: Value Objects (`EntityId`, `Email`, `Slug`, `Money`) & Fast Trace IDs

> **Source**: `packages/kboot-ddd/kboot_ddd.k` (L35–L148, L298–L463)  
> **Role**: Zero-heap, parse-don't-validate value objects that reject malformed primitives at construction, plus lock-free thread-local trace ID generation (`> 30M ops/s`).

## 1. Value Object & Utility API Reference

| Type / Group | Function / Method | Signature | Invariant Enforced |
| :--- | :--- | :--- | :--- |
| **`EntityId`** | `entity_id_new` / `entity_id_from` / `a.eq(b)` | `entity_id_from(raw) -> EntityId, bool` | Fixed `u8[..63]`, rejects empty strings & control bytes |
| **`Email`** | `email_parse` | `email_parse(raw) -> Email, bool` | Trims, lowercases, validates `@` and domain labels |
| **`Slug`** | `slug_parse` | `slug_parse(raw) -> Slug, bool` | Lowercase ASCII `[a-z0-9-]`, no leading/trailing/double `-` |
| **`Money`** | `money_new` / `a.add(b)` / `a.sub(b)` | `money_new(minor, currency) -> Money, bool` | Exact `i64` minor units + 3-letter ISO currency; rejects cross-currency arithmetic & `i64` overflow |
| **Time & IDs** | `now_ms`, `now_sec`, `uuid_v4`, `new_id_str`, `clip` | `clip(s, cap) -> const u8[:]` | Safe slicing & RFC 4122 UUIDs |
| **Tracing** | `fast_trace_id`, `fast_trace_id_trc` | `fast_trace_id_trc() -> u8[..63]` | Lock-free PRNG trace IDs for hot HTTP paths |

## 2. Example & Test Pattern

```k
let price, ok1 = kboot_ddd::money_new(4900, "USD");
let tax, ok2 = kboot_ddd::money_new(392, "USD");
assert(ok1 && ok2);
let total, err = price.add(tax);
assert(err.is_ok() && total.amount_minor == 5292);

let eur, _ = kboot_ddd::money_new(100, "EUR");
let _, cross_err = price.add(eur);
assert(!cross_err.is_ok() && cross_err.http_status() == 422);

let em, em_ok = kboot_ddd::email_parse("  Roy@Kense.AI ");
assert(em_ok && em.raw[..] == "roy@kense.ai");
```

- Never store currency in `f64`. Use `fast_trace_id_trc()` for request tracing and `kboot_auth::generate_token` (OS CSPRNG) for security tokens.
- Previous: [Decorators & Aggregates](kboot-ddd.html) · Next: [DomainError & UnitOfWork](kboot-ddd-errors-uow.html)
