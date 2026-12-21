# 第 15 章 · 租约分布锁、两阶段配额预扣与代际失效 L1+L2 缓存

本地 L1 缓存命中仅需 **~15 ns**，而一次跨网络 Redis L2 往返需要 **~100–300 µs**——相差 **10,000 倍**；但朴素 L1 缓存会在权限吊销后吐出过期脏数据。本章剖析 KBoot 如何以 `WITHOUT ROWID` 聚簇索引跑出 `998.4K ops/s` 租约分布锁、用两阶段预扣守恒配额，并用 O(1) 代际号在 64 槽直接映射 L1 与 Redis L2 间取得零脏读一致性。

---

## 15.1 `WITHOUT ROWID` B-Tree 聚簇与 `DistributedLock`（`998.4K ops/s`）

SQLite 普通表会维护一棵隐藏整数 `rowid` 主 B-Tree 和第二棵 `PRIMARY KEY (name TEXT)` 二级索引树，每次点查需两次树遍历。将 TTL 缓存与锁表设为 `WITHOUT ROWID` 后，整行直接聚簇在主键 B-Tree 叶子页内，页访问次数减半——使 `cache_put_get` 达到 **`1.81M ops/s`**（快于 Rust 1.20 倍），`dist_lock_cycle` 达到 **`998.4K ops/s`**（快于 Rust 1.16 倍）。

`kboot_orm::lock_acquire`（`kboot_orm.k:4261`）与 `lock_acquire_guard`（`kboot_orm.k:4330`）在行内持久化 `(name, owner_token, lease_epoch, expires_at_ms)`：接管过期锁严格递增 `lease_epoch`，`lock_release` 带条件 `WHERE name = ? AND owner_token = ? AND lease_epoch = ?`，苏醒的僵尸旧锁持有者永不可能误删新锁（`DistributedLock.tla`：`MutualExclusion`、`NoStaleOwnerRelease`）。

---

## 15.2 线性化两阶段 `QuotaReservation`（`QuotaReservation.tla`）

针对长耗时 AI Token 与 GPU 计费，KBoot 通过 `quota_set_limit` → `quota_reserve` → `quota_settle` / `quota_release`（`kboot_orm.k:5670-5850`）原子维护 `used_units + SUM(active reserved_units) <= limit_units`：请求前按 `res_id` 幂等预扣估算额，成功后按实际用量转入 `used` 并自动退还差额，失败或超时取消全额归还（`BudgetNeverExceeded`、`ReservationConservation`）。

---

## 15.3 直接映射 64 槽 L1 + Redis L2 `LayeredCache`（`LayeredCacheInvalidation.tla`）

`kboot_realtime::LayeredCache`（`packages/kboot-realtime/kboot_realtime.k:1308-1419`）使用 64 槽定长直接映射数组（`entries: L1CacheEntry[64]`）：
- **位掩码直映**：`(hash(key) & 63) as i64` 零除法、零链表指针追踪；
- **代际门禁读取（`layered_cache_get`）**：仅当 `occupied && key 匹配 && entry.epoch == cache.cache_epoch && expires_at_ms > now_ms` 时返回 `CACHE_HIT_L1`，否则驱逐旧槽穿透 Redis L2 并携带当前 `cache_epoch` 回填；
- **单键失效（`layered_cache_invalidate`）**：清 L1 + `DEL` L2 + 可选 Pub/Sub 广播；
- **O(1) 全局闪清（`layered_cache_bump_epoch`）**：单条整数加一（`cache.cache_epoch += 1`，~1 ns）瞬时作废全部 64 个 L1 槽，无需遍历内存（`NoStaleReadAfterInvalidate`、`NoRevokedEntryServedFromL1`）。

---

下一章：**[第 16 章 · ACID 任务队列、`lease_epoch` 围栏与 `task_scope()` 协程池 →](ch16-queues-zombie-fencing-worker-pools.md)**
