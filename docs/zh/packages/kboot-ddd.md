# `kboot-ddd`：10 个领域装饰器、限界上下文与聚合根状态机

> **所属子包**：`packages/kboot-ddd/kboot_ddd.k`（920 行，100% Pure K，仅依赖 `std` + `json`）  
> **核心职责**：为整个 KBoot 框架提供与 HTTP/SQL 完全解耦的领域建模内核——10 个编译期 DDD 装饰器、`AggregateMeta` 双版本乐观锁状态机、`SpecResult` 规约组合与 `ddd_manifest_json` 领域清单导出。

## 1. 10 个编译期 DDD 装饰器

所有装饰器均通过 `import kboot.prelude;` 无前缀可用，并在编译期写入元数据表供 `kboot_ddd::ddd_manifest_json(out)` 与 `@EventListener` 派发引擎消费：

| 装饰器 | 作用目标 | 签名 | 工程语义 |
| :--- | :--- | :--- | :--- |
| `@BoundedContext` | `struct` | `@BoundedContext("billing", "1.0")` | 声明限界上下文边界与契约版本 |
| `@Aggregate` | `struct` | `@Aggregate("Order", "billing")` | 声明聚合根及其归属限界上下文 |
| `@Entity` | `struct` | `@Entity("OrderLine")` | 声明聚合内部具有唯一标识的实体 |
| `@ValueObject` | `struct` | `@ValueObject("ShippingAddress")` | 声明不可变值对象 |
| `@DomainEventMeta` | `struct` | `@DomainEventMeta("order.paid", 1)` | 声明领域事件契约名与 Schema 版本 |
| `@CommandHandler` | `fn` | `@CommandHandler("CreateOrder")` | 标注写模型命令处理器 |
| `@QueryHandler` | `fn` | `@QueryHandler("GetOrderView")` | 标注读模型查询处理器 |
| `@EventListener` | `fn` | `@EventListener("order.paid")` | 在 `kboot_listeners::*` 中注册编译期事件订阅者 |
| `@Policy` | `fn` | `@Policy("order", "refund")` | 标注业务准入策略函数 |
| `@Invariant` | `fn` | `@Invariant("amount_positive")` | 标注聚合不变量守卫函数 |

## 2. `AggregateMeta` 结构体与双版本生命周期

每个需要并发写保护的聚合根都内嵌或关联一个 `AggregateMeta`（值 `struct`，可嵌套）：

```k
struct AggregateMeta {
    id: u8[..63] = "",
    version: i64 = 1,        // 内存中待提交的目标版本号
    loaded_version: i64 = 0, // 数据库中已持久化的基准版本号
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    deleted_at_ms: i64 = 0,  // > 0 表示已软删除
}
```

| 函数 / 流畅方法 | 签名 | 版本变化与语义 |
| :--- | :--- | :--- |
| `aggregate_create` | `aggregate_create(prefix) -> AggregateMeta` | 生成带前缀 ID，`version = 1, loaded_version = 0` |
| `aggregate_reconstitute` | `aggregate_reconstitute(id, ver, c_ms, u_ms, d_ms) -> AggregateMeta` | 从数据库重建聚合，`version = ver, loaded_version = ver` |
| `aggregate_touch` / `m.touch` | `touch(m) -> AggregateMeta&` | 每次业务变更前调用：`version += 1`，刷新 `updated_at_ms` |
| `aggregate_mark_persisted` / `m.mark_persisted` | `mark_persisted(m) -> AggregateMeta&` | 持久化**提交成功后**调用：`loaded_version = version` |
| `aggregate_soft_delete` / `m.soft_delete` | `aggregate_soft_delete(m) -> DomainError` | 设置 `deleted_at_ms = now_ms()` 并推进版本；重复删除报错 |
| `aggregate_is_deleted` / `m.is_deleted` | `is_deleted(m) -> bool` | 判断 `deleted_at_ms > 0` |
| `aggregate_check_optimistic` / `m.check_optimistic` | `check_optimistic(m, expected_ver) -> DomainError` | 校验 `loaded_version == expected_ver`，不等返回 `err_concurrency` |

## 3. 规约模式（`SpecResult`）组合业务规则

`SpecResult` 支持链式布尔组合（`and` / `or` / `not`）并直接转为 `DomainError`：

```k
@Policy("order", "cancel")
fn can_cancel_order(status: const u8[:], is_shipped: bool) -> DomainError {
    let not_closed = if status != "cancelled" { kboot_ddd::spec_ok() } else { kboot_ddd::spec_fail("already cancelled") };
    let not_shipped = if !is_shipped { kboot_ddd::spec_ok() } else { kboot_ddd::spec_fail("order already shipped") };
    return not_closed.and(not_shipped).to_error("order");
}
```

## 4. `TenantScope`、`CorrelationContext` 与架构清单导出

- `TenantScope`：封装多租户隔离上下文（`workspace_id` / `tenant_id`）。
- `CorrelationContext`：通过 `kboot_ddd::correlation_new(actor_kind, actor_id, workspace_id)` 自动生成追踪 ID 与因果链，随领域事件一并落入 Outbox。
- `kboot_ddd::ddd_manifest_json(out)`：在编译期枚举所有 `@BoundedContext`、`@Aggregate`、`@Entity`、`@EventListener` 并输出架构拓扑 JSON，可用于 CI 架构守护或可视化大盘。

## 5. 常见陷阱

- **首次插入后忘记 `mark_persisted()`**：`aggregate_create` 初始 `loaded_version = 0, version = 1`。执行 `db.insert(...)` 成功后务必调用 `meta.mark_persisted()`，随后更新前调用 `meta.touch()`（`1 -> 2`），`db_cas_version` 才会执行 `WHERE id = ? AND version = 1`。
- **事务未提交前不要调用 `mark_persisted()`**：在显式 `db.transaction()` 中应等到提交成功后再推进 `loaded_version`，避免事务回滚后内存版本失真。

- 下一篇：[kboot-ddd · EntityId、Email、Slug、Money 与追踪 ID](kboot-ddd-values.html) · [kboot-ddd · DomainError、UnitOfWork 与事件监听](kboot-ddd-errors-uow.html)
- 教材配套：[第 3 章 · DDD 领域建模、值对象与工作单元](../tutorial/ch03-ddd-modeling.html)
