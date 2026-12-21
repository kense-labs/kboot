# Chapter 15 · Lease-Fenced Locks, Two-Phase Quotas & Epoch-Invalidated L1+L2 Cache

Distributed coordination primitives trade off latency against consistency. A local L1 cache read hits DRAM/L1d in **~15 nanoseconds** whereas a Redis L2 round-trip over loopback/LAN takes **~100–300 microseconds**—a **10,000x latency gap**—yet naive L1 caches serve stale revoked permissions. This chapter dissects KBoot's lease-fenced `DistributedLock` (`998.4K ops/s`), linearizable two-phase `QuotaReservation`, and direct-mapped L1+L2 `LayeredCache` with O(1) epoch invalidation.

---

## 15.1 `WITHOUT ROWID` B-Tree Clustering & `DistributedLock` (`998.4K ops/s`)

In SQLite, standard tables store a hidden integer `rowid` B-tree plus a *second* B-tree index for `PRIMARY KEY (name TEXT)`—forcing two B-tree traversals per lookup. Defining TTL cache and lock tables as `WITHOUT ROWID` clusters the entire row directly inside the primary-key B-tree leaf page, halving B-tree page touches and pushing `cache_put_get` to **`1.81M ops/s`** (`1.20x` Rust) and `dist_lock_cycle` to **`998.4K ops/s`** (`1.16x` Rust).

`kboot_orm::lock_acquire` (`kboot_orm.k:4261`) and RAII `kboot_orm::lock_acquire_guard` (`kboot_orm.k:4330`) store `(name, owner_token, lease_epoch, expires_at_ms)`:
- Stealing an expired lock atomically increments `lease_epoch = lease_epoch + 1`.
- `kboot_orm::lock_release` (`kboot_orm.k:4317`) executes `DELETE FROM _kboot_locks WHERE name = ? AND owner_token = ? AND lease_epoch = ?`—a paused process waking up after lease expiry matches 0 rows and can never delete the new holder's lock (`DistributedLock.tla`: `MutualExclusion`, `NoStaleOwnerRelease`).

---

## 15.2 Linearizable Two-Phase `QuotaReservation` (`QuotaReservation.tla`)

Metering long-running AI tokens or GPU seconds cannot wait until completion (10 concurrent callers reading `used = 0` would overspend the quota 10x). KBoot enforces `used_units + SUM(active reserved_units) <= limit_units` atomically (`kboot_orm.k:5670-5850`):
1. `kboot_orm::quota_set_limit(db, account_key, period_id, limit_units)` establishes the period ceiling.
2. `kboot_orm::quota_reserve(db, account_key, res_id, estimated_units, ttl_ms, now_ms)` checks `used + reserved + estimated <= limit` and inserts an idempotent leased reservation keyed by `res_id`.
3. `kboot_orm::quota_settle(db, res_id, actual_units, now_ms)` converts `actual_units` into permanent `used` and refunds unused headroom (`estimated - actual`).
4. `kboot_orm::quota_release(db, res_id, now_ms)` (or TTL expiry reclamation) refunds the full reservation on error or cancellation (`BudgetNeverExceeded`, `ReservationConservation`).

---

## 15.3 Direct-Mapped 64-Slot L1 + Redis L2 `LayeredCache` (`LayeredCacheInvalidation.tla`)

`kboot_realtime::LayeredCache` (`packages/kboot-realtime/kboot_realtime.k:1308-1419`) bridges the 10,000x latency gap between L1d (~15 ns) and Redis L2 (~200 µs) without heap allocations or hash-bucket pointer chasing:

```k
struct L1CacheEntry {
    key: u8[..127] = "",
    val: u8[..511] = "",
    epoch: i64 = 0,
    expires_at_ms: i64 = 0,
    occupied: bool = false,
}

struct LayeredCache {
    entries: L1CacheEntry[64] = [L1CacheEntry { .. }; 64],
    cache_epoch: i64 = 1,
    l1_hits: i64 = 0,
    l2_hits: i64 = 0,
    misses: i64 = 0,
    invalidations: i64 = 0,
}
```

- **1-Bitmask Direct Mapping (`l1_slot_index`)**: `(hash(key) & 63) as i64` maps directly to 1 of 64 contiguous slots (zero modulo division, zero linked-list chaining).
- **Epoch-Gated L1 Read (`kboot_realtime::layered_cache_get`)**: Returns `CACHE_HIT_L1` **only** if `occupied && entry.key == key && entry.epoch == cache.cache_epoch && entry.expires_at_ms > now_ms`; otherwise evicts the stale slot, reads L2 Redis (`GET`), and backfills L1 stamped with `cache.cache_epoch`.
- **Single-Key Invalidation (`kboot_realtime::layered_cache_invalidate`)**: Clears L1, sends `DEL` to Redis L2, and optionally broadcasts on a Redis Pub/Sub channel.
- **O(1) Global Flush (`kboot_realtime::layered_cache_bump_epoch`)**: Executes `cache.cache_epoch += 1` (1 integer add, ~1 ns)—instantly invalidating all 64 L1 entries on tenant revocation or policy change without scanning memory (`NoStaleReadAfterInvalidate`, `NoRevokedEntryServedFromL1`).

---

Next: **[Chapter 16 · ACID Job Queues, `lease_epoch` Fencing & `task_scope()` Worker Pools →](ch16-queues-zombie-fencing-worker-pools.md)**
