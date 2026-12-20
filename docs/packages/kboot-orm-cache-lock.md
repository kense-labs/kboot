# `kboot-orm`: Embedded TTL Cache & Fenced `DistributedLock`

> **Source**: `packages/kboot-orm/kboot_orm.k` (L1881–L1895, L4181–L4330)  
> **Formal Proof**: `specs/tla/DistributedLock.tla` (`MutualExclusion`, `MonotonicFenceEpoch`, `NoStaleRelease`)

## 1. Embedded TTL Cache API (`_kboot_cache`)

| Function | Signature | Behavior |
| :--- | :--- | :--- |
| `cache_put` | `cache_put(db, key, value, ttl_ms, now_ms) -> DomainError` | Upserts value with overflow-safe expiration timestamp |
| `cache_get` | `cache_get(db, key, now_ms, out&) -> bool` | Returns `true` only if present and unexpired |
| `cache_forget` | `cache_forget(db, key) -> bool` | Evicts a single key |
| `cache_increment` | `cache_increment(db, key, delta, ttl_ms, now_ms) -> i64, DomainError` | Atomic counter increment with TTL |
| `cache_prune_expired` | `cache_prune_expired(db, now_ms) -> i64` | Batch-purges expired entries (called by `maintenance_tick`) |

## 2. Fenced Distributed Lock API (`_kboot_locks`)

Every acquisition issues a monotonically increasing `fence_epoch` and random `token` so a paused former owner can never renew or delete a newer owner's lock:

| API | Signature | Safety Guarantee |
| :--- | :--- | :--- |
| `db.with_lock` | `with_lock<Body>(db, name, ttl_ms, now_ms) -> DomainError` | Scoped acquire -> run block -> release; returns `409 Concurrency` if busy |
| `lock_acquire` | `lock_acquire(db, name, ttl_ms, now_ms, lock_out&) -> bool, DomainError` | Atomic acquire/takeover on expiry, advancing `fence_epoch += 1` |
| `lock_renew` | `lock_renew(db, lock&, ttl_ms, now_ms) -> bool, DomainError` | Extends lease only if `(token, fence_epoch)` still matches |
| `lock_release` | `lock_release(db, lock) -> bool, DomainError` | Conditional delete guarded by `(token, fence_epoch)` |
| `lock_fence_check` | `lock_fence_check(db, lock, now_ms) -> bool` | Re-verifies active ownership before external side effects |

```k
let err = db.with_lock("billing:reconcile", 15000, kboot_ddd::now_ms()) {
    reconcile_accounts(db)
};
```

- Previous: [Transactions & Outbox](kboot-orm-transactions.html) · Textbook: [Chapter 4](../tutorial/ch04-orm-transactions.html)
