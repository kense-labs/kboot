# `kboot-orm`：持久化 TTL 缓存与 `fence_epoch` 分布式锁

> **源码位置**：`packages/kboot-orm/kboot_orm.k`（L1881–L1895, L4181–L4330）  
> **形式化验证**：`specs/tla/DistributedLock.tla`（MutualExclusion · MonotonicFenceEpoch · NoStaleRelease）

## 1. 零外部依赖的持久化 TTL 缓存

无需为中小规模缓存额外运维 Redis，`_kboot_cache` 直接复用业务数据库（SQLite WAL 或 PostgreSQL），支持精确毫秒 TTL 过期、懒失效与原子计数递增：

| 函数 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `init_cache_and_lock_tables` | `init_cache_and_lock_tables(db) -> DomainError` | 创建 `_kboot_cache` 与 `_kboot_locks`（`bootstrap_storage` 自动调用） |
| `cache_put` | `cache_put(db, key, value, ttl_ms, now_ms) -> DomainError` | 写入或覆盖缓存项，带饱和过期时间计算（防 `now_ms + ttl_ms` 溢出） |
| `cache_get` | `cache_get(db, key, now_ms, out) -> bool` | 未过期返回 `true` 并写入 `out`；不存在或已过期返回 `false` |
| `cache_forget` | `cache_forget(db, key) -> bool` | 主动删除缓存键 |
| `cache_increment` | `cache_increment(db, key, delta, ttl_ms, now_ms) -> i64, DomainError` | 原子自增整数计数器（常用于配额统计与滑动窗口计数） |
| `cache_prune_expired` | `cache_prune_expired(db, now_ms) -> i64` | 批量清理过期条目（`kboot::maintenance_tick` 自动调用） |

## 2. 带单调 `fence_epoch` 围栏的分布式锁（`DistributedLock.tla`）

普通分布式锁在进程发生长暂停（Stop-the-World / 网络分区）后极其危险：旧持锁者苏醒后可能误删新持锁者的锁，或向下游存储写入陈旧数据。`kboot-orm` 的 `DistributedLock` 为每次成功抢锁颁发全局单调递增的 `fence_epoch` + 随机 `token`：

```k
struct DistributedLock {
    name: u8[..127] = "",
    token: u8[..63] = "",
    fence_epoch: i64 = 0, // 单调递增围栏纪元，供下游存储校验防脑裂
    expires_at_ms: i64 = 0,
}
```

| 函数 / 方法 | 签名 | 并发安全保障 |
| :--- | :--- | :--- |
| `db.with_lock` | `with_lock<Body>(db, name, ttl_ms, now_ms) -> DomainError` | 自动抢锁 -> 执行尾随块 -> `defer` 释放锁；抢锁失败返回 `err_concurrency` |
| `lock_acquire` | `lock_acquire(db, name, ttl_ms, now_ms, lock_out&) -> bool, DomainError` | 仅当锁空闲或已过期时原子夺锁并推进 `fence_epoch += 1` |
| `lock_renew` | `lock_renew(db, lock&, ttl_ms, now_ms) -> bool, DomainError` | 仅在 `(token, fence_epoch)` 匹配且未过期时续租，绝不续约他人锁 |
| `lock_release` | `lock_release(db, lock) -> bool, DomainError` | 条件删除 `WHERE name=? AND token=? AND fence_epoch=?`，绝不误删新持锁者 |
| `lock_fence_check` | `lock_fence_check(db, lock, now_ms) -> bool` | 执行关键外部副作用前二次确认当前租约与纪元仍有效 |

## 3. 完整代码配方与单元测试

```k
// 1. 便捷临界区块（注意：尾随代码块内禁止写 return！）
let err = db.with_lock("billing:daily_close", 15000, kboot_ddd::now_ms()) {
    run_daily_close(db)
};
if !err.is_ok() { return err; }

// 2. 长任务显式持有 + 续租 + 围栏校验
var lk = DistributedLock { .. };
let got, lerr = kboot_orm::lock_acquire(db, "payout:batch", 10000, 1000, lk);
assert(got && lerr.is_ok() && lk.fence_epoch == 1);

// 另一节点在租约内抢锁失败
var lk2 = DistributedLock { .. };
let got2, _ = kboot_orm::lock_acquire(db, "payout:batch", 10000, 5000, lk2);
assert(!got2);

// 租约过期后新节点夺锁，fence_epoch 单调递增为 2；旧节点 release/renew 全部被安全拒绝！
let got3, _ = kboot_orm::lock_acquire(db, "payout:batch", 10000, 12000, lk2);
assert(got3 && lk2.fence_epoch == 2);
let old_rel, _ = kboot_orm::lock_release(db, lk);
assert(!old_rel);
```

- 上一篇：[kboot-orm · 事务、CAS 与事务外箱](kboot-orm-transactions.html)
- 教材配套：[第 4 章 · ORM 引擎、迁移校验、CAS 与事务外箱](../tutorial/ch04-orm-transactions.html)
