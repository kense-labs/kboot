# Chapter 15 · Lease-Fenced Locks, Two-Phase Quotas & Epoch-Invalidated L1+L2 Cache

Distributed coordination primitives live on a steep hardware latency gradient: an in-process L1 cache hit resolves in **~15 nanoseconds**, a local SQLite `WITHOUT ROWID` B-tree lookup resolves in **~550 nanoseconds**, and a Redis L2 round-trip over LAN takes **~100–300 microseconds**—a **10,000x spread**. This chapter dissects how KBoot halves SQLite B-tree page walks to reach **`998.4K ops/s`** on `DistributedLock` and **`1.81M ops/s`** on TTL caches, enforces linearizable two-phase `QuotaReservation`, and eliminates L1 zombie reads with an O(1) `cache_epoch` flush.

---

## 15.1 `WITHOUT ROWID` Clustered B-Trees & Lease-Fenced `DistributedLock` (`998.4K ops/s`)

In SQLite, a regular table with `PRIMARY KEY (name TEXT)` builds **two separate B-trees**: a secondary index B-tree mapping `name -> hidden rowid`, plus a primary table B-tree mapping `rowid -> row columns`. Every point lookup walks both trees (~6 4 KiB page probes).

Declaring lock and cache tables as **`WITHOUT ROWID`** collapses the entire row directly into the leaf page of a single clustered B-tree keyed by `name`—cutting 4 KiB page-cache probes in **half**! That single storage-layout decision drives:
- **`cache_put_get`**: **`1.81M ops/s`** (`1.20x` faster than Rust `1.51M ops/s`)
- **`dist_lock_cycle`**: **`998.4K ops/s`** (`1.16x` faster than Rust `858.5K ops/s`)

### Why Naive Locks Fail & How `lease_epoch` Closes the Window (`DistributedLock.tla`)
If Process A holds `billing_sweep` (`ttl = 30s`), pauses for 35 seconds during an OS stall, and wakes up after Process B acquired the lock, a naive `DELETE FROM locks WHERE name = 'billing_sweep'` destroys Process B's active lock.

`kboot_orm::lock_acquire` (`kboot_orm.k:4261`) and RAII `kboot_orm::lock_acquire_guard` (`kboot_orm.k:4330`) persist `(name, owner_token, lease_epoch, expires_at_ms)`:

```k
using var guard = kboot_orm::lock_acquire_guard(db, "billing_sweep", 30000, kboot_ddd::now_ms());
if !guard.held {
    return kboot_ddd::err_conflict("lock_busy", "another node holds billing_sweep");
}
// Pass `guard.lock.lease_epoch` to downstream storage writes as a monotonic fencing token!
// Scope exit calls `lock_release`:
//   DELETE FROM _kboot_locks WHERE name = ? AND owner_token = ? AND lease_epoch = ?
```

Stealing an expired row strictly increments `lease_epoch = lease_epoch + 1`, so Process A's stale `(owner_token, lease_epoch)` matches `0` rows (`MutualExclusion`, `NoStaleOwnerRelease`).

---

## 15.2 Linearizable Two-Phase `QuotaReservation` (`QuotaReservation.tla`)

Metering long-running AI LLM calls or GPU jobs cannot wait until completion: if a tenant has 10,000 tokens remaining and 10 concurrent requests all check `used = 0` upfront, all 10 proceed and overspend by 10x.

KBoot enforces `used_units + SUM(active reserved_units) <= limit_units` atomically via **Reserve -> Settle / Release** (`kboot_orm.k:5670-5850`):

```k
// 1. Set period cap (e.g. 100,000 tokens/day)
let _ = kboot_orm::quota_set_limit(db, "org_acme:tokens", "2026-12-21", 100000);

// 2. Atomically reserve estimated worst-case tokens BEFORE calling the LLM (idempotent by res_id)
let st, rerr = kboot_orm::quota_reserve(db, "org_acme:tokens", "req_9812", 4000, 60000, now_ms);
if !rerr.is_ok() || st <= 0 { return kboot_ddd::err_rate_limited("quota_exhausted", "daily token quota exceeded"); }

// 3a. On completion (actual=1350): moves 1350 -> used, refunds 2650 headroom atomically!
let _, serr = kboot_orm::quota_settle(db, "req_9812", 1350, now_ms);

// 3b. On failure / cancel: refunds all 4000 reserved units immediately (or upon lease expiry)
// let _, _ = kboot_orm::quota_release(db, "req_9812", now_ms);
```

Because `res_id` is unique, network retries calling `quota_reserve` or `quota_settle` twice never double-charge (`BudgetNeverExceeded`, `ReservationConservation`).

---

## 15.3 Direct-Mapped 42.5 KiB L1 + Redis L2 `LayeredCache` (`LayeredCacheInvalidation.tla`)

`kboot_realtime::LayeredCache` (`packages/kboot-realtime/kboot_realtime.k:1308-1419`) packs 64 contiguous slots (`64 × ~664 B ≈ 42.5 KiB` — fitting **100% inside a single core's L2 cache**) with zero heap pointers:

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
    l1_hits: i64 = 0, l2_hits: i64 = 0, misses: i64 = 0, invalidations: i64 = 0,
}
```

- **1-Cycle Index (`l1_slot_index`)**: `(hash(key) & 63) as i64` — bitwise mask instead of slow integer modulo division; zero linked-list buckets.
- **Epoch-Gated Read (`kboot_realtime::layered_cache_get`)**: Returns `CACHE_HIT_L1` (~15 ns) **only** when `occupied && key == target && entry.epoch == cache.cache_epoch && expires_at_ms > now_ms`. Otherwise evicts the stale slot, queries L2 Redis (`GET`, ~200 µs), and backfills L1 tagged with `cache.cache_epoch`.
- **Single-Key Invalidation (`kboot_realtime::layered_cache_invalidate`)**: Clears L1, sends `DEL` to Redis L2, and optionally broadcasts `key` via Redis Pub/Sub to sibling pods.
- **O(1) Global Emergency Flush (`kboot_realtime::layered_cache_bump_epoch`)**: Executes `cache.cache_epoch += 1` (1 integer add, ~1 ns), instantaneously invalidating all 64 L1 entries on tenant suspension or `KPolicy` revocation without scanning 42.5 KiB of memory (`NoStaleReadAfterInvalidate`, `NoRevokedEntryServedFromL1`).

---

Next: **[Chapter 16 · ACID Job Queues, `lease_epoch` Fencing & `task_scope()` Worker Pools →](ch16-queues-zombie-fencing-worker-pools.md)**
