# 第 3 章：DDD 领域建模、值对象、业务规约与工作单元

> 本章目标：用 `kboot-ddd` 建立不依赖 HTTP 和 SQL 的纯净领域层——掌握 10 个领域装饰器、`EntityId`/`Email`/`Slug`/`Money` 值对象、`AggregateMeta` 版本状态机、`SpecResult` 规约组合、`DomainError` 到 HTTP 状态码的一一映射，以及 `EventCollector` + `UnitOfWork` 领域事件编排。

## 3.1 领域层为什么必须零依赖基础设施

在传统 MVC 代码中，Controller 里混杂着 JSON 解析、SQL `UPDATE`、金额浮点计算和 HTTP 400/409 状态码拼装，导致业务规则无法脱离数据库和 HTTP Server 独立单测。

KBoot 的 `kboot-ddd` 位于 13 个子包的最底层（仅依赖 `std` 与 `json`，**不依赖** `kboot-http` 与 `kboot-orm`）：
- 领域层只关心 **值对象合法性**、**聚合不变量**、**`DomainError` 错误语义** 与 **领域事件记录**。
- HTTP 层只负责把 `DomainError` 交给 `resp.error(err)` 映射为精确的状态码与 JSON。
- ORM 层只负责把聚合状态与 `UnitOfWork` 中的事件放进同一个数据库事务。

## 3.2 不可变值对象：`EntityId`、`Email`、`Slug`、`Money`

所有值对象都在构造时完成严格校验，拒绝非法状态进入内存：

```k
// 1. 带业务前缀的安全实体 ID（自动生成随机后缀并拒绝控制字符）
let oid = kboot_ddd::entity_id_new("ord");
let parsed_id, id_ok = kboot_ddd::entity_id_from(raw_input);

// 2. 规范化小写邮箱与 URL Slug
let email, email_ok = kboot_ddd::email_parse("  Alice@Kense.AI "); // -> "alice@kense.ai"
let slug, slug_ok = kboot_ddd::slug_parse("kboot-billing-v2");

// 3. 整数最小货币单位 Money（永不使用 f64 存金额！防跨币种错算 + 防溢出）
let price, ok1 = kboot_ddd::money_new(4900, "USD"); // $49.00
let tax, ok2 = kboot_ddd::money_new(392, "USD");    // $3.92
let total, add_err = price.add(tax);                // -> 5292 USD

// 若误把 EUR 加到 USD，立即返回 DomainError (ErrorKind.Invariant -> HTTP 422)
let eur, _ = kboot_ddd::money_new(100, "EUR");
let _, mismatch_err = price.add(eur);
assert(!mismatch_err.is_ok());
```

## 3.3 `DomainError` 统一错误契约与链式组合

`kboot-ddd` 定义了 9 种标准领域错误类型（`ErrorKind`），在 HTTP 层通过 `resp.error(err)` 自动映射为一致的 JSON 结构 `{"error":{"kind":"...","code":"...","message":"..."}}`：

| 构造函数 | `ErrorKind` | HTTP 状态码 | 典型业务场景 |
| :--- | :--- | :---: | :--- |
| `ok_err()` | `Ok` | `200` | 操作成功 |
| `err_validation(field, msg)` | `Validation` | `422` | 字段格式错误、非法参数 |
| `err_not_found(code, msg)` | `NotFound` | `404` | 订单 / 租户不存在 |
| `err_unauthorized(msg)` | `Unauthorized` | `401` | 缺少或过期的 Bearer Token |
| `err_forbidden(msg)` | `Forbidden` | `403` | 角色或 ACL 权限不足 |
| `err_conflict(code, msg)` | `Conflict` | `409` | 唯一键冲突、重复提交 |
| `err_invariant(code, msg)` | `Invariant` | `422` | 跨币种运算、已取消订单不可发货 |
| `err_concurrency(msg)` | `Concurrency` | `409` | 乐观锁 CAS 版本冲突、过期租约 |
| `err_rate_limited(msg)` | `RateLimited` | `429` | 触发 `@Throttle` 限流 |
| `err_infra(code, msg)` | `Infra` | `500` | 数据库 I/O 失败、网络故障 |

`DomainError` 还支持函数式组合子 `and_then`、`or_else`、`tap_err`、`tap_ok`，彻底告别深层嵌套的 `if !err.is_ok()`：

```k
let err = validate_order_invariants(order)
    .and_then() { ctx.db.insert(order) }
    .and_then() { enqueue_receipt(ctx.db, order) }
    .tap_err() { e => logger.warn(e.message[..], req.trace_id[..]); };
```

## 3.4 规约模式（`SpecResult`）组合复杂业务规则

当准入条件由多个业务规则拼装时，使用 `SpecResult` 的 `and` / `or` / `not` / `to_error` 组合子，避免散落的布尔判断：

```k
fn can_refund_order(status: const u8[:], amount_cents: i64, days_since_paid: i64) -> DomainError {
    let is_paid = if status == "paid" { kboot_ddd::spec_ok() } else { kboot_ddd::spec_fail("order must be paid") };
    let has_amt = if amount_cents > 0 { kboot_ddd::spec_ok() } else { kboot_ddd::spec_fail("amount must be positive") };
    let in_window = if days_since_paid <= 30 { kboot_ddd::spec_ok() } else { kboot_ddd::spec_fail("refund window expired") };
    return is_paid.and(has_amt).and(in_window).to_error("order");
}
```

## 3.5 `AggregateMeta` 版本生命周期与乐观锁不变量

每个 DDD 聚合根都通过 `AggregateMeta` 追踪双版本号：`loaded_version`（数据库当前已持久化版本）与 `version`（内存中待提交的目标版本）：

1. **新建聚合**：`var meta = kboot_ddd::aggregate_create("ord");` -> `version = 1, loaded_version = 0`。
2. **首次入库后**：执行 `db.insert(...)` 成功后调用 `meta.mark_persisted()` -> `loaded_version = 1`。
3. **从库重建**：`var meta = kboot_ddd::aggregate_reconstitute(id, row_ver, c_ms, u_ms, d_ms);` -> `version = row_ver, loaded_version = row_ver`。
4. **领域变更**：修改状态前调用 `meta.touch()` -> `version += 1` 且刷新 `updated_at_ms`（此时 `version > loaded_version`）。
5. **CAS 落库**：`kboot_orm::db_cas_version(db, "orders", meta)` 原子执行 `UPDATE orders SET version = ?, updated_at_ms = ? WHERE id = ? AND version = ?`。若受影响行数为 `0`，立即返回 `err_concurrency`（HTTP 409）！
6. **软删除**：`kboot_ddd::aggregate_soft_delete(meta)` 设置 `deleted_at_ms` 并自增版本；重复删除返回领域冲突错误。

> **关键不变量**：在显式 `db.transaction()` 中，**绝对不要**在 `db_commit` 之前提前推进 `loaded_version`！如果事务回滚，内存中 `loaded_version` 仍保持旧值，重放或重试不会破坏乐观锁（此不变量已由 `specs/tla/OptimisticLock.tla` 穷举证明）。

## 3.6 编译期 CQRS 总线 + `EventCollector` + `UnitOfWork` + 异步 `@EventListener` 闭环

写模型命令在应用层 `@CommandHandler`（`namespace kboot_commands`）内独占 `using var tx` 与 `UnitOfWork` 事务边界；HTTP 控制器严禁直连数据库，只负责校验并调用 `await kboot_ddd::dispatch_command`：

```k
@EventListener("order.paid")
async fn kboot_listeners::on_order_paid(
    ctx: const AppCtx&,
    rec: kboot_ddd::DomainEventRecord,
    payload_json: const u8[:]
) {
    let _ = ctx; let _ = rec;
    // 事务已成功提交后才执行副作用（如刷新读缓存、推送 WebSocket）
    let _ = kboot_realtime::ws_hub_broadcast_text(g_ws_hub, "orders:live", payload_json);
}

@Command("orders.mark_paid")
struct MarkOrderPaidCmd { order_id: u8[..63] = "" }

@CommandHandler("orders.mark_paid")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: MarkOrderPaidCmd) -> bool, DomainError {
    var meta = kboot_ddd::aggregate_reconstitute(cmd.order_id[..], 1, 0, 0, 0);
    let corr = kboot_ddd::correlation_new("human", "op@kense.ai", "billing");
    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };
    let _ = meta.touch();
    let _ = events.record("order.paid", "Order", meta, corr, "{\"status\":\"paid\"}");
    let e_stage = uow.begin().and_then() { uow.stage_events(events) };
    if !e_stage.is_ok() { return false, e_stage; }

    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let tx_err = kboot_orm::db_cas_version(tx.db, "orders", meta).and_then() {
        let _, e_out = kboot_orm::flush_uow_outbox(tx.db, uow);
        e_out
    };
    if !tx_err.is_ok() { let _ = uow.rollback(); return false, tx_err; }
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { let _ = uow.rollback(); return false, cerr; }
    let _ = meta.mark_persisted();
    let _ = uow.commit();
    let _ = kboot_ddd::uow_dispatch_listeners(uow, ctx);
    return true, kboot_ddd::ok_err();
}
```

## 3.7 动手练习

1. 用 `kboot_ddd::money_new` 与 `money_sub` 实现一个 `Wallet` 聚合的扣款函数：要求同币种校验且余额不可为负（违背时返回 `err_invariant("insufficient_funds", ...)`）。
2. 为 `order.refunded` 编写一个 `@EventListener("order.refunded")` 监听器，并写单测证明当 `db.transaction()` 回滚时，`uow.rollback()` 后不会触发任何监听器且 `_kboot_outbox` 记录数为 `0`。

- 上一章：[第 2 章 · HTTP 路由、鉴权与 128B LUT 校验](ch02-http-validation.html)
- 下一章：[第 4 章 · ORM 引擎、迁移校验、CAS 与事务外箱](ch04-orm-transactions.html)
- 延伸参考：[kboot-ddd 装饰器与聚合](../packages/kboot-ddd.html) · [kboot-ddd 值对象](../packages/kboot-ddd-values.html) · [kboot-ddd 错误与 UoW](../packages/kboot-ddd-errors-uow.html)
