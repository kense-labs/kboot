# 第 4 章：ORM 引擎、Schema 迁移、事务外箱与租约分布锁

> 本章目标：深入 `kboot-orm`（4,330 行纯 K 实现）的底层能力——掌握双引擎统一接口（SQLite WAL + 64 槽 LRU 预编译缓存 / 纯 K PostgreSQL v3 SCRAM-SHA-256）、编译期 CRUD 与 `QueryBuilder` 防注入、带校验和的迁移与热备、事务外箱中继（`OutboxRelay.tla`），以及内建 TTL 缓存与租约围栏分布式锁（`DistributedLock.tla`）。

## 4.1 统一数据库句柄 `Db`：开发用 SQLite，生产无缝切 PostgreSQL

`kboot-orm` 隐藏了底层驱动差异，一套业务代码同时兼容嵌入式 SQLite（通过 `extern` 直接绑定系统 `libsqlite3`，自动开启 WAL、外键与 `busy_timeout`，每连接配 64 槽 LRU 预编译缓存，热点查询高达 **659k ops/s**）与纯 K 实现的 PostgreSQL Wire Protocol v3（支持 SCRAM-SHA-256 认证与 `?` 到 `$1..$N` 自动 SQL 改写）：

```k
// 通过统一 URL 自动选择后端，并用 `using var` 确保作用域退出或 async 取消时确定性释放：
// - ":memory:" 或 "orders.db" -> 本地 SQLite WAL
// - "postgres://app:secret@127.0.0.1:5432/billing" -> 纯 K PostgreSQL v3
using var db = kboot_orm::db_open_using(app.db_path[..]);
if db.handle == 0 { exit(1); }

// 异步非阻塞 PostgreSQL 16 SCRAM-SHA-256 直连：
// using var pg = await kboot_orm::pg_connect_scram_only_async("127.0.0.1", 5432, "app", "secret", "billing", 5000);

// 一键创建全部框架内部表 + 自动建表所有 kboot_models::* 结构体
assert(kboot::bootstrap_app(db).is_ok());
```

## 4.2 编译期 CRUD 与防 SQL 注入的 `QueryBuilder`

在 `kboot_models` 命名空间定义 `@Table` 模型后，即可获得零反射 CRUD 与分页：

```k
// 插入 / 更新 / 覆盖写入
let _ = kboot_orm::insert_model(db, order);
let _ = kboot_orm::upsert_model(db, order);
let updated, e_upd = kboot_orm::update_model(db, order);

// 按主键读取到结构体或直接输出零拷贝 JSON
var loaded = kboot_models::Order { .. };
let found, e_find = kboot_orm::find_by_id<kboot_models::Order>(db, "ord_123", loaded);

var page_json: u8[>..] = [];
let total, e_pg = kboot_orm::paginate_model_json<kboot_models::Order>(
    db, "id", true, 1, 20, page_json
);
```

对于动态组合查询，`QueryBuilder`（`root struct`）提供流畅链式 API，并在执行前通过 `qb_validate` 严格校验表名、列名、别名与运算符白名单，全部条件值均通过参数化绑定（`?`），彻底杜绝 SQL 注入：

```k
var qb = QueryBuilder { .. };
var rows_json: u8[>..] = [];
let n, err = qb
    .from("orders")
    .select("id, customer_email, amount_cents, status")
    .where_eq_if(status_filter.len > 0, "status", status_filter)
    .where_int_if(min_cents > 0, "amount_cents", ">=", min_cents)
    .where_in("status", "created,paid")
    .order_desc("amount_cents")
    .paginate_json(db, page, per_page, rows_json);
```

## 4.3 校验和保护迁移与在线热备恢复

生产环境切忌“悄悄修改历史迁移 SQL”。`run_migration_checked` 会把每次迁移的 `checksum` 写入 `_kboot_migrations` 表；一旦历史文件被篡改，启动阶段立即拒绝运行并返回 `DomainError`：

```k
let applied, em = kboot_orm::run_migration_checked(
    db,
    "20260401_001",
    "add_order_refund_reason",
    "ALTER TABLE orders ADD COLUMN refund_reason TEXT NOT NULL DEFAULT '';",
    "sha256:9f86d081884c7d659a2feaa0c55ad015"
);
if !em.is_ok() { return em; }

// 在线热备（SQLite Online Backup API，无需停机锁死读流量）
assert(kboot_orm::db_backup_to_file(db, "/var/backups/orders-20260401.db").is_ok());
```

## 4.4 嵌套 Savepoint 与 `db.transaction()`

在 KBoot 中，所有需要原子性的多表写操作都应放进 `db.transaction()`；如果业务内部存在局部可重试子步骤，可使用 Savepoint：

```k
let tx_err = db.transaction() {
    let e1 = db.insert(order);
    if !e1.is_ok() { e1 } else {
        let e_sp = kboot_orm::db_savepoint(db, "optional_audit");
        if !e_sp.is_ok() { e_sp } else {
            let e_aud = write_audit_row(db, order);
            if !e_aud.is_ok() {
                let _ = kboot_orm::db_rollback_to(db, "optional_audit");
                let _ = kboot_orm::db_release_savepoint(db, "optional_audit");
                kboot_ddd::ok_err() // 审计失败不回滚主订单
            } else {
                kboot_orm::db_release_savepoint(db, "optional_audit")
            }
        }
    }
};
```

## 4.5 事务外箱中继（`OutboxRelay.tla`）

第 3 章已演示如何通过 `flush_uow_outbox(db, uow)` 把领域事件与业务写操作放在同一事务中。下游中继器（Relay Worker）按以下三步安全投递到 Webhook 或消息总线：

```k
var ev = kboot_orm::ClaimedOutboxEvent { .. };
var payload: u8[>..] = [];
let has_ev, e_claim = kboot_orm::outbox_claim_next_bounded(
    db, kboot_ddd::now_ms(), 30000, 5, ev, payload
);
if has_ev && e_claim.is_ok() {
    // 执行外部投递（需在下游结合 kboot-mesh 的 mesh_inbox_accept 做幂等去重）
    let delivered = deliver_to_downstream(ev.id[..], ev.event_type[..], payload[..]);
    if delivered {
        // 内部带 lease_epoch 围栏检查：若超时被别的节点抢占，此处返回 false 拒绝双提交
        let _ = kboot_orm::outbox_mark_published(db, ev);
    } else {
        let _ = kboot_orm::outbox_mark_failed(db, ev, 5, kboot_ddd::now_ms(), 1000);
    }
}
```

## 4.6 零依赖 TTL 缓存与带 `fence_epoch` 围栏的分布式锁

无需额外架设 Redis 即可在单二进制内拥有持久化 TTL 缓存与跨进程分布式锁：

```k
// 1. TTL 缓存（含原子计数器）
let now = kboot_ddd::now_ms();
let _ = kboot_orm::cache_put(db, "rate:tenant:acme", "enterprise", 60000, now);
var cached: u8[>..] = [];
if kboot_orm::cache_get(db, "rate:tenant:acme", now, cached) {
    // 命中缓存
}
let reqs, _ = kboot_orm::cache_increment(db, "quota:acme:202604", 1, 86400000, now);

// 2. 自动加锁/解锁的便捷块
let err = db.with_lock("reconcile:daily", 15000, now) {
    run_daily_reconciliation(db)
};

// 3. 长任务手动持有 + 续租 + 围栏校验（防 GC/OS 暂停导致的过期僵尸写）
var lock = DistributedLock { .. };
let ok, lerr = kboot_orm::lock_acquire(db, "settlement:batch", 10000, now, lock);
if ok && lerr.is_ok() {
    defer { let _ = kboot_orm::lock_release(db, lock); }
    // 执行敏感写入前再次验证当前 lease epoch 仍为最新持有者
    if kboot_orm::lock_fence_check(db, lock, kboot_ddd::now_ms()) {
        let _ = kboot_orm::lock_renew(db, lock, 10000, kboot_ddd::now_ms());
    }
}
```

## 4.7 动手练习

1. 参考 [examples/saas_console/tests/test_saas_console.k](../../../examples/saas_console/tests/test_saas_console.k.html)，编写并发乐观锁测试：复制两份 `AggregateMeta`，两者都调用 `touch()`，验证先执行 `db_cas_version` 的成功推进到 `version=2`，后执行的收到 `409 Conflict`。
2. 观察 `kboot_orm::db_cache_hits(db)` 与 `db_cache_misses(db)`：连续执行 100 次 `find_by_id_json`，确认后 99 次全部命中 64 槽 LRU 预编译缓存。

- 上一章：[第 3 章 · DDD 聚合、Money 与 DomainError](ch03-ddd-modeling.html)
- 下一章：[第 5 章 · 配置审计、脱敏日志与 Prometheus 指标](ch05-config-observability.html)
- 延伸参考：[kboot-orm 连接池与 LRU](../packages/kboot-orm.html) · [kboot-orm 事务、CAS 与外箱](../packages/kboot-orm-transactions.html) · [kboot-orm 缓存与分布锁](../packages/kboot-orm-cache-lock.html)
