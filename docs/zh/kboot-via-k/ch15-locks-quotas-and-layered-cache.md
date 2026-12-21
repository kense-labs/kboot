# 第 15 章 · 租约分布锁、两阶段配额预扣与代际失效 L1+L2 缓存

分布式协作原语跨越了剧烈的硬件延迟阶梯：进程内 L1 缓存命中仅需 **~15 ns**，本地 SQLite `WITHOUT ROWID` B-Tree 查询需 **~550 ns**，跨网 Redis L2 往返则需 **~100–300 µs**（相差 **10,000 倍**）。本章剖析 KBoot 如何通过 `WITHOUT ROWID` 将 B-Tree 访页减半（跑出 `998.4K ops/s` 分布锁与 `1.81M ops/s` TTL 缓存）、以两阶段预扣实现线性化配额计费，并用 O(1) `cache_epoch` 根除 L1 僵尸读。

---

## 15.1 `WITHOUT ROWID` 聚簇 B-Tree 与租约围栏 `DistributedLock`（`998.4K ops/s`）

SQLite 默认带 `PRIMARY KEY (name TEXT)` 的普通表会维护**两棵 B-Tree**（`name -> rowid` 二级索引树 + `rowid -> 行数据` 主表树），每次点查需遍历 ~6 张 4 KiB 页。改为 **`WITHOUT ROWID`** 后，整行直接聚簇在主键 B-Tree 叶子页内，页缓存访问次数直接**减半**：
- **`cache_put_get`**：**`1.81M ops/s`**（快于 Rust `1.51M ops/s` 1.20 倍）；
- **`dist_lock_cycle`**：**`998.4K ops/s`**（快于 Rust `858.5K ops/s` 1.16 倍）。

### 为何朴素锁必然失效与 `lease_epoch` 根治（`DistributedLock.tla`）
若进程 A 持锁 30s 期间因调度停顿 35s，进程 B 已接管该锁，进程 A 苏醒后执行无条件 `DELETE` 将误删 B 的活锁。`kboot_orm::lock_acquire`（`kboot_orm.k:4261`）与 `lock_acquire_guard`（`kboot_orm.k:4330`）持久化 `(name, owner_token, lease_epoch, expires_at_ms)`：

```k
using var guard = kboot_orm::lock_acquire_guard(db, "billing_sweep", 30000, kboot_ddd::now_ms());
if !guard.held {
    return kboot_ddd::err_conflict("lock_busy", "another node holds billing_sweep");
}
// 可将 guard.lock.lease_epoch 作为单调写围栏透传给下游存储；
// 离开作用域自动执行：DELETE FROM _kboot_locks WHERE name = ? AND owner_token = ? AND lease_epoch = ?
```

接管过期锁严格递增 `lease_epoch`，旧持锁者匹配 0 行（`MutualExclusion`、`NoStaleOwnerRelease`）。

---

## 15.2 线性化两阶段 `QuotaReservation`（`QuotaReservation.tla`）

长耗时 AI Token / GPU 计费不能等请求完成再扣减（10 路并发同时读到 `used = 0` 会超卖 10 倍）。KBoot 通过原子 **预扣（Reserve）→ 结算（Settle）/ 释放（Release）**（`kboot_orm.k:5670-5850`）守恒 `used_units + SUM(active reserved_units) <= limit_units`：

```k
let _ = kboot_orm::quota_set_limit(db, "org_acme:tokens", "2026-12-21", 100000);

// 1. 调 LLM 前先按 res_id 幂等预扣最大估算额（4000 Token）
let st, rerr = kboot_orm::quota_reserve(db, "org_acme:tokens", "req_9812", 4000, 60000, now_ms);
if !rerr.is_ok() || st <= 0 { return kboot_ddd::err_rate_limited("quota_exhausted", "daily token quota exceeded"); }

// 2a. 完成后按实际消耗（1350）转入 used 并自动退还 2650 余量
let _, serr = kboot_orm::quota_settle(db, "req_9812", 1350, now_ms);

// 2b. 失败或取消时调 quota_release 全额释放（或由租约到期自动回收）
```

因 `res_id` 唯一，网络重试重复调用 `quota_reserve`/`quota_settle` 永不重复计费（`BudgetNeverExceeded`、`ReservationConservation`）。

---

## 15.3 常驻 L2 的 42.5 KiB 直接映射 L1 + Redis L2 `LayeredCache`（`LayeredCacheInvalidation.tla`）

`kboot_realtime::LayeredCache`（`packages/kboot-realtime/kboot_realtime.k:1308-1419`）将 64 个定长槽位连续排列（`64 × ~664 B ≈ 42.5 KiB`，**完整装入单核 L2 缓存**，零堆指针）：

```k
struct L1CacheEntry {
    key: u8[..127] = "", val: u8[..511] = "",
    epoch: i64 = 0, expires_at_ms: i64 = 0, occupied: bool = false,
}

struct LayeredCache {
    entries: L1CacheEntry[64] = [L1CacheEntry { .. }; 64],
    cache_epoch: i64 = 1,
    l1_hits: i64 = 0, l2_hits: i64 = 0, misses: i64 = 0, invalidations: i64 = 0,
}
```

- **单周期位掩码映射**：`(hash(key) & 63) as i64` 替代取模除法，零链表桶；
- **代际门禁读取（`layered_cache_get`）**：仅当 `occupied && key 匹配 && entry.epoch == cache.cache_epoch && expires_at_ms > now_ms` 时 15 ns 命中 L1，否则驱逐旧槽穿透 L2 Redis（~200 µs）并携当前 `cache_epoch` 回填；
- **单键失效（`layered_cache_invalidate`）**：清 L1 + `DEL` L2 + 可选 Pub/Sub 广播给集群兄弟节点；
- **O(1) 全局闪清（`layered_cache_bump_epoch`）**：仅执行 1 条 `cache.cache_epoch += 1`（~1 ns），租户封禁或 `KPolicy` 策略吊销时无需扫描 42.5 KiB 内存即刻作废全部 L1 槽位（`NoStaleReadAfterInvalidate`、`NoRevokedEntryServedFromL1`）。

---

下一章：**[第 16 章 · ACID 任务队列、`lease_epoch` 围栏与 `task_scope()` 协程池 →](ch16-queues-zombie-fencing-worker-pools.md)**
