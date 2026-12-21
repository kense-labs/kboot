# `kboot-ddd`：12 个领域与 CQRS 装饰器、编译期 CQRS 总线与聚合根状态机

> **所属子包**：`packages/kboot-ddd/kboot_ddd.k`（100% Pure K，仅依赖 `std` + `json`）  
> **核心职责**：为整个 KBoot 框架提供与 HTTP/SQL 完全解耦的领域建模与 CQRS 内核——12 个编译期 DDD/CQRS 装饰器（`@Command`/`@Query`/`@CommandHandler`/`@QueryHandler`/`@EventListener` 及 `*Sync` 逃生口）、零反射异步优先 CQRS 总线（`dispatch_command`/`dispatch_query`）、`AggregateMeta` 双版本乐观锁状态机、`SpecResult` 规约组合以及 `ddd_manifest_json` / `cqrs_manifest_json` 导出。

## 1. 12 个编译期 DDD 与 CQRS 装饰器

所有装饰器均通过 `import kboot.prelude;` 无前缀可用，并在编译期写入元数据表供 `ddd_manifest_json`、`cqrs_manifest_json` 与 `@EventListener` 派发引擎消费：

| 装饰器 | 作用目标 | 签名 | 工程语义 |
| :--- | :--- | :--- | :--- |
| `@BoundedContext` | `struct` | `@BoundedContext("billing", "1.0")` | 声明限界上下文边界与契约版本 |
| `@Aggregate` | `struct` | `@Aggregate("Order", "billing")` | 声明聚合根及其归属限界上下文 |
| `@Entity` | `struct` | `@Entity("OrderLine")` | 声明聚合内部具有唯一标识的实体 |
| `@ValueObject` | `struct` | `@ValueObject("ShippingAddress")` | 声明不可变值对象 |
| `@DomainEventMeta` | `struct` | `@DomainEventMeta("order.paid", 1)` | 声明领域事件契约名与 Schema 版本 |
| `@Command` | `struct` | `@Command("orders.create")` | 声明 CQRS 写模型命令 DTO |
| `@Query` | `struct` | `@Query("orders.get")` | 声明 CQRS 读模型查询 DTO |
| `@CommandHandler` / `@CommandHandlerSync` | `async fn` / `fn` | `@CommandHandler("orders.create")` | 异步优先写模型处理器（`kboot_commands::execute`；同步用 `execute_sync`） |
| `@QueryHandler` / `@QueryHandlerSync` | `async fn` / `fn` | `@QueryHandler("orders.get")` | 异步优先读模型处理器（`kboot_queries::ask`；同步用 `ask_sync`） |
| `@EventListener` / `@EventListenerSync` | `async fn` / `fn` | `@EventListener("order.paid")` | 在 `kboot_listeners::*` 中注册异步/同步编译期事件订阅者 |
| `@Policy` | `fn` | `@Policy("order", "refund")` | 标注业务准入策略函数 |
| `@Invariant` | `fn` | `@Invariant("amount_positive")` | 标注聚合不变量守卫函数 |

## 1.1 编译期异步优先 CQRS 总线（控制器零 DB 耦合）

KBoot 强制接口层（`kboot_routes::*`）保持极薄——控制器严禁直接调用 `ctx.db` 或 `kboot_orm`，只负责参数校验、通过编译期总线派发命令/查询，以及将 `DomainError` 映射为精确 HTTP 状态码：

```k
// 应用层写模型（namespace kboot_commands）—— 独占 `using var tx` 与持久化边界
@CommandHandler("orders.create")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: CreateOrderCmd) -> OrderView, DomainError {
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    // ... 写入聚合、flush_uow_outbox 并提交事务 ...
}

// 接口层薄控制器（namespace kboot_routes）—— 零 DB/ORM 调用！
@Post("/v1/orders")
async fn kboot_routes::create_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let view, err = await kboot_ddd::dispatch_command<OrderView>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, view);
}
```

- `await kboot_ddd::dispatch_command<Out>(ctx, cmd)` 与 `await kboot_ddd::dispatch_query<Out>(ctx, q)` 在编译期经由 K 原生静态重载直接单态化派发，零运行时查表。
- 同步逃生口统一使用 `dispatch_command_sync<Out>(ctx, cmd)` / `dispatch_query_sync<Out>(ctx, q)`。
- `kboot_ddd::cqrs_manifest_json(out)` 导出全部 `@Command` / `@Query` / `@CommandHandler` / `@QueryHandler` 契约清单，便于 CI 架构审计。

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
