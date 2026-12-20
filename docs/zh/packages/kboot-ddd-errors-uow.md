# `kboot-ddd`：`DomainError` 映射、`EventCollector` 与 `UnitOfWork` 工作单元

> **源码位置**：`packages/kboot-ddd/kboot_ddd.k`（L152–L295, L560–L918）  
> **核心职责**：用统一的 `DomainError` 替代隐式异常与散落的 HTTP 状态码，并用 `EventCollector` + `UnitOfWork` 确保领域事件与数据库事务严格同生共死（提交落箱 + 内存监听，回滚零残留）。

## 1. `DomainError` 错误矩阵与组合子

`DomainError` 是纯值 `struct`（无堆分配），内含 `kind: ErrorKind`、`code: u8[..63]`、`message: u8[..255]`。在 HTTP 层只需一行 `let _ = resp.error(err);` 即可输出规范状态码与 JSON：

| 构造函数 | `ErrorKind` | HTTP 状态码 | 适用场景 |
| :--- | :--- | :---: | :--- |
| `kboot_ddd::ok_err()` | `Ok` | `200` | 成功无错误 |
| `kboot_ddd::err_validation(field, msg)` | `Validation` | `422` | 参数格式或输入规则错误 |
| `kboot_ddd::err_not_found(code, msg)` | `NotFound` | `404` | 资源不存在 |
| `kboot_ddd::err_unauthorized(msg)` | `Unauthorized` | `401` | 未认证或令牌失效 |
| `kboot_ddd::err_forbidden(msg)` | `Forbidden` | `403` | 已认证但无权限 |
| `kboot_ddd::err_conflict(code, msg)` | `Conflict` | `409` | 唯一约束冲突、重复幂等提交 |
| `kboot_ddd::err_invariant(code, msg)` | `Invariant` | `422` | 业务不变量违背（如跨币种、余额不足） |
| `kboot_ddd::err_concurrency(msg)` | `Concurrency` | `409` | 乐观锁 CAS 冲突、租约围栏过期 |
| `kboot_ddd::err_rate_limited(msg)` | `RateLimited` | `429` | 触发限流 |
| `kboot_ddd::err_infra(code, msg)` | `Infra` | `500` | 数据库/网络底层故障 |

**流畅组合子方法**：
- `err.is_ok() -> bool` / `err.http_status() -> i32` / `err.format_json(out)` / `err.map_message(msg)`
- `err.and_then() { next_err }`：仅在当前成功时执行下一步，否则短路透传错误
- `err.or_else() { fallback_err }`：仅在失败时执行恢复逻辑
- `err.tap_err() { e => ... }` / `err.tap_ok() { ... }`：零侵入旁路打日志或指标

## 2. `EventCollector` 与 `UnitOfWork` 完整 API

两者均为 `root struct`（必须在函数局部声明，按 `&` 传入）：

| 组件 | 函数 / 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- | :--- |
| **`EventCollector`** | `collector_record` / `c.record` | `collector_record(c, event_type, agg_type, meta, corr, payload_json)` | 记录一条带追踪上下文与聚合版本的领域事件 |
| **`EventCollector`** | `collector_payload` / `c.payload` | `payload(c, idx) -> const u8[:]` | 读取第 `idx` 条事件的 JSON 载荷 |
| **`EventCollector`** | `format_domain_event_json` | `format_domain_event_json(c, idx, out)` | 序列化为标准事件信封 JSON |
| **`UnitOfWork`** | `uow_begin` / `u.begin` | `begin(u) -> DomainError` | 将 UoW 状态从 `Idle` 切换至 `Active` |
| **`UnitOfWork`** | `uow_mark_dirty` / `u.mark_dirty` | `mark_dirty(u) -> DomainError` | 标记本事务存在脏聚合修改 |
| **`UnitOfWork`** | `uow_stage_events` / `u.stage_events` | `stage_events(u, events) -> DomainError` | 将 `EventCollector` 中事件安全转移进 UoW 暂存区并清空收集器 |
| **`UnitOfWork`** | `uow_commit` / `u.commit` | `commit(u) -> DomainError` | 数据库事务提交成功后调用，允许后续派发内存监听器 |
| **`UnitOfWork`** | `uow_rollback` / `u.rollback` | `rollback(u) -> UnitOfWork&` | 数据库事务失败回滚时丢弃全部暂存事件 |
| **`UnitOfWork`** | `uow_dispatch_listeners` / `u.dispatch_listeners` | `dispatch_listeners(u, ctx) -> i64` | 静态派发所有匹配 `kboot_listeners::*` 上的 `@EventListener` 函数 |

## 3. 生产级 CAS + UnitOfWork + Outbox 原子闭环

```k
fn pay_order(
    db: const Db&,
    ctx: AppCtx&,
    meta: AggregateMeta&,
    corr: const CorrelationContext&,
    payload_json: const u8[:]
) -> DomainError {
    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };

    // 1. 领域态变更：推进目标版本号并在内存中记录事件（尚未发包）
    let _ = meta.touch();
    let _ = kboot_ddd::collector_record(events, "order.paid", "Order", meta, corr, payload_json);
    let e_init = uow.begin().and_then() { uow.stage_events(events) };
    if !e_init.is_ok() { return e_init; }

    // 2. 在同一个 ACID 数据库事务中完成乐观锁 CAS 更新 + Outbox 落箱
    let tx_err = db.transaction() {
        kboot_orm::db_cas_version(db, "orders", meta).and_then() {
            let _, e_out = kboot_orm::flush_uow_outbox(db, uow);
            e_out
        }
    };
    if !tx_err.is_ok() {
        let _ = uow.rollback(); // 零幻影事件！
        return tx_err;
    }

    // 3. 事务提交成功后才推进内存 loaded_version 并触发 @EventListener
    let _ = meta.mark_persisted();
    let _ = uow.commit();
    let _ = uow.dispatch_listeners(ctx);
    return kboot_ddd::ok_err();
}
```

- 上一篇：[kboot-ddd · EntityId、Money 与追踪 ID](kboot-ddd-values.html)
- 延伸阅读：[kboot-orm · 事务、CAS 与事务外箱](kboot-orm-transactions.html) · [第 3 章 · DDD 领域建模](../tutorial/ch03-ddd-modeling.html)
