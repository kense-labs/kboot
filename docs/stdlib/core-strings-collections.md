# K Standard Library · Core, Strings, Slices & Collections

Before diving into KBoot's web, ORM, and microservices packages, it helps to know the core **K Standard Library (`stdlib/`)** primitives you will use in every handler and domain module. K ships **188 zero-dependency pure-K modules** (including **65 SMT-verified core modules**). Every module is imported by name (e.g. `import std;`, `import dictionary;`) with zero external setup.

> For the complete 188-module specification, see the upstream [K Standard Library Reference](https://kense-labs.github.io/klang/docs/stdlib.html).

---

## 1. Conventions & Array / Slice Kinds You Must Know

K's standard library uses four consistent signatures across all containers and strings (in K, a string is simply UTF-8 `u8` bytes):

| Type Syntax | Meaning | Where Used in KBoot |
| :--- | :--- | :--- |
| `u8[N]` / `u8[..N]` | Fixed-length or fixed-capacity inline buffer (stack-resident, 0 heap) | Struct fields (`id: u8[..63]`, `email: u8[..127]`), `async fn` parameters |
| `u8[>..]` | Grow-only dynamic builder buffer | Output parameters (`out: u8[>..]&`), JSON formatting, `read_file` |
| `const u8[:]` / `T[:]` | Read-only / mutable slice view (zero-copy, any array coerces to it) | Function inputs (`trim(s)`, `parse_int(s)`, `find(s, sub)`) |
| `T?` and `val, bool` | Optional reference (`if x { ... }`) or two-result scalar (`let v, ok = parse_int(s);`) | Safe lookups (`d.get(k)`) and parsing without exceptions |

**Key idioms**:
- **UFCS (Uniform Function Call Syntax)**: `xs.sort()`, `d.insert(k, v)`, `r.rand_range(1, 6)` work identically to free functions.
- **Trailing blocks**: `xs.find() { it > 3 }`, `sort(xs) { a, b => a.age < b.age }`, `each_split(line, ',') { part => ... }`.
- **Builders over hidden allocations**: Text functions append into a caller-owned `out: u8[>..]&` buffer; use `str(a, b, ...)` when you want a fresh string.

---

## 2. `std` — Scalars, Bits, Hashing, Strings & Arrays (`import std;`)

`std` lives in the global namespace (no `std::` prefix needed).

### Scalars, Bit Ops & Constant-Time Primitives
```k
fn min<T>(a: T, b: T) -> T
fn max<T>(a: T, b: T) -> T
fn clamp<T>(x: T, lo: T, hi: T) -> T
fn abs<T>(x: T) -> T
fn next_pow2(x: i64) -> i64
fn popcount(x: u64) -> i64          // 1 CPU instruction on x86-64/ARM64
fn clz(x: u64) -> i64               // Leading zeros (64 for 0)
fn ctz(x: u64) -> i64               // Trailing zeros (64 for 0)
fn rotl<N>(x: u32, n: N) -> u32     // Also rotr & u64 overloads
fn byte_swap(x: u32) -> u32         // Also u16, u64
fn swap<T>(a: T&, b: T&)

// Constant-time security & 128-bit arithmetic
fn ct_eq(a: const u8[:], b: const u8[:]) -> bool
fn ct_select_u64(cond: u64, a: u64, b: u64) -> u64
fn secure_zero(buf: u8[:])          // Volatile wipe preventing dead-store elimination
```

### Strings, Parsing, Formatting & SIMD Byte Sets
```k
// Parsing & formatting
let n, ok = parse_int(trim(field));                 // base 10 default (2..36 supported)
let u, ok_u = parse_uint(hex_str, 16);
let f, ok_f = parse_flt("3.14159");

var out: u8[>..] = [];
format(out, "order=", id, " cents=", amount);       // Fast built-in formatter
format_int(out, 255, 16, 4, '0');                   // "00ff"
format_flt(out, 12.345, 2);                         // "12.35"

// Zero-copy slicing & splitting (returns slices into original buffer)
let clean = trim(raw);                              // Also trim_start, trim_end
let k, v, found = split_once(header_line, ':');     // Like Go's strings.Cut
each_split(csv_line, ',') { part => handle(trim(part)); };
let idx = find(url, "://");                         // -1 if not found (also rfind)
let ok_p = starts_with(path, "/v1/") && ends_with(path, ".json");
join(out, parts, ", ");
format_replaced(out, text, "\r\n", "\n");

// ASCII classification (`ascii::` included with `import std;`) & UTF-8
ascii::is_digit(c); ascii::is_alpha(c); ascii::is_alnum(c); ascii::hex_value(c);
each_utf8(text) { cp => ... };
push_utf8(out, 0x1F680);

// SIMD-accelerated multi-byte search (SSE2/SSSE3 on x86-64, NEON 64B/step on ARM64)
let delims = byte_set(",\"\n");                     // Construct once outside loop!
let pos = find_any(payload, delims);
```

### Arrays, Searching, Sorting, Hashing & PRNG
```k
// Search & predicates
let hit = items.find() { it.amount > 100 };         // Returns Item? reference
let pos = position(ids, target_id);                 // -1 if absent (also contains)
let n_ok = count(orders) { it.status == "paid" };   // Also any, all, sum
let idx, exists = binary_search(sorted_ids, target_id);

// Transform & sort
let big = filter(orders) { it.amount > 1000 };
let totals = map(orders) { it.amount };
sort(orders) { a, b => a.amount < b.amount };       // Also stable_sort, reverse, dedup

// Fast hashing & splitmix64 PRNG
let h = hash_combine(hash(org_id), hash(user_id));
var r = rng { os.random_seed() };
let dice = r.rand_range(1, 6);                      // Uniform [1, 6] without modulo bias
```

---

## 3. `dictionary<K, V>`, `slot_pool<T>` & `exception`

### `dictionary` (`import dictionary;`)
Open-addressed power-of-2 hash map with linear probing, 31-bit hash tags, and backward-shift deletion (2/3 load factor):

```k
import std;
import dictionary;

var counts = dictionary<const u8[:], i64> {};
counts.reserve(128);
each_split(text, ' ') { word =>
    counts.update(word, 0) { it += 1; };            // Single lookup: insert 0 if absent, then mutate
};
let n = counts.get("kboot");
if n { print("count=", n, "\n"); }                  // Finish using `n` before mutating `counts` again
counts.each() { k, v => print(k, ":", v, "\n"); };
```

> **Borrow-liveness tip**: Because `counts` may grow on `insert`/`update`, finish using any reference returned by `get` before the next mutation on `counts`—or use `counts.update(k, default) { ... }` to look up and mutate in one call.

### `slot_pool<T>` & `slice_pool<T>` (`import slot_pool;` / `import slice_pool;`)
Stable, reusable arena allocators for graphs, sessions, and entity registries (`root struct slot_pool<T>`):
- `p.alloc_ref(val)` / `p.alloc_index(val)` allocate stable handles without invalidating existing references.
- `p.free(idx)` / `p.recycle_all()` recycle slots in O(1) without shrinking backing storage.

### `exception` (`import exception;`)
Lexically checked typed exceptions built on K's `return ... from` (no runtime stack unwinding overhead):
```k
import exception;

fn parse_port(s: const u8[:]) -> i64 {
    let p, ok = parse_int(s);
    if !ok || p <= 0 || p > 65535 { exception::throw(str("invalid port: ", s)); }
    return p;
}

exception::try<u8[]>(fn() { let _ = parse_port("99999"); }) { err =>
    print("caught: ", err, "\n");
};
```
*(In KBoot HTTP/DDD code, prefer returning `kboot_ddd::DomainError` over `exception::throw` so every error maps deterministically to RFC 9457 HTTP status codes.)*

---

## 4. When to Use K `std` vs KBoot Modules

| Need | Use K Stdlib (`stdlib/`) | Use KBoot (`packages/`) |
| :--- | :--- | :--- |
| String slicing, parsing, sorting, maps | `std`, `dictionary`, `slot_pool` | Built directly on `std` |
| HTTP server, routing, validation, OpenAPI | Low-level `http.*` | `kboot-http` + `kboot-validation` (compile-time `@Get`/`@Post`, 422, `@Throttle`) |
| SQLite / PostgreSQL + transactions + Outbox | Low-level `sql` / `net.pgwire` | `kboot-orm` (`@Table`, 64-slot LRU, `TxGuard`, `PgAsyncPool`, RLS) |
| Auth, JWT rotation, Argon2id, TOTP MFA | Low-level `crypto.*` | `kboot-auth` (64-slot HMAC midstate, strict JWT, TOTP fencing, JWKS tombstones) |

---

Next: **[K Stdlib 2 · OS, Files, Time, JSON & Encodings →](os-time-json-encoding.md)**
