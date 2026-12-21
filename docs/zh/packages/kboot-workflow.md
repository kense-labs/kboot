# `kboot-workflow`：`@WorkflowDef`、记忆化 `wf_step` 与确定性重放引擎

> **所属子包**：`packages/kboot-workflow/kboot_workflow.k`（682 行，100% Pure K）  
> **核心职责**：内嵌在应用二进制与业务数据库中的持久化工作流引擎——无需部署 Temporal / Cadence 独立集群，即可通过确定性重放 + 步骤级记忆化（`wf_step`）可靠编排跨小时、跨天的多步长事务。

## 1. 记忆化重放核心原理

每当工作流从头重放（例如收到外部审批信号后被唤醒，或进程崩溃重启后由 Worker 接管）：
1. 执行到 `kboot_workflow::wf_step(db, wf_id, "hold_balance", out_buf) { out => ... }` 时，先查询 `_kboot_workflow_steps(workflow_id, step_key)`。
2. **命中历史已完成记录**：直接将持久化的 `result_json` 写入 `out_buf` 并返回 `true`，**彻底跳过代码块内的外部副作用（如扣款/发邮件）**！
3. **首次执行**：运行尾随代码块（返回 `bool`）；成功则持久化结果并继续下一步，失败则返回 `false` 供外层触发重试或逆序 Saga 补偿。

## 2. 核心生命周期与记忆化 API 参考

| 函数 / `WorkflowHandle` 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `init_workflow_tables` | `init_workflow_tables(db) -> DomainError` | 初始化 `_kboot_workflows`、`_kboot_workflow_steps`、`_kboot_workflow_signals`（`bootstrap_storage` 自动调用） |
| `wf_start` | `wf_start(db, name, workspace_id, input_json, id_out&) -> DomainError` | 创建一条新的 `"running"` 状态工作流实例并返回 `workflow_id` |
| `wf_step<Body>` / `wf.step` | `wf_step(db, wf_id, step_key, result_out&) { out => bool } -> bool` | 记忆化执行副作用步骤（注意：尾随代码块内禁止 `return`，最后表达式须为 `bool`） |
| `wf_load_step` / `wf_save_step` | `wf_load_step(db, wf_id, step_key, result_out&) -> bool` | 底层读写步骤结果表 |
| `wf_complete` / `wf.complete` | `wf_complete(db, wf_id, output_json) -> DomainError` | 将工作流终结为 `"completed"` 并持久化最终输出 |
| `wf_fail` / `wf.fail` | `wf_fail(db, wf_id, error_msg) -> DomainError` | 将工作流终结为 `"failed"` 并记录失败原因 |
| `wf_status` / `wf.status` | `wf_status(db, wf_id, status_out&) -> bool` | 查询当前状态（`"running"` / `"waiting_signal"` / `"sleeping"` / `"completed"` / `"failed"`） |
| `dispatch_workflow<Ctx>` | `dispatch_workflow(db, ctx&, wf_id) -> bool, DomainError` | 按工作流名在 `kboot_workflows::*` 中静态派发 `@WorkflowDef` 函数 |
| `wf_acquire_lease` / `wf_release_lease` | `wf_acquire_lease(db, wf_id, ttl_ms, now_ms, lease&) -> bool, DomainError` | 基于 `DistributedLock` 防止多个节点同时并发重放同一 `workflow_id` |
| `workflows_manifest_json` | `workflows_manifest_json(out&)` | 编译期导出全部 `@WorkflowDef` 名称与版本清单 |

## 3. 确定性重放代码配方

```k
@WorkflowDef("invoice.settle", 1)
async fn kboot_workflows::settle_invoice(db: Db, ctx: const BillingCtx&, wf_id: const u8[:]) -> DomainError {
    let wf = kboot_workflow::wf_handle(wf_id);

    // 即使进程在步骤 2 崩溃重启，步骤 1 直接命中 _kboot_workflow_steps 缓存，绝不二次扣费！
    var charge_res: u8[>..] = [];
    if !wf.step(db, "charge_card", charge_res) { out => charge_customer_card(ctx, out) } {
        return wf.fail(db, "card_declined");
    }

    var receipt_res: u8[>..] = [];
    if !wf.step(db, "issue_receipt", receipt_res) { out => emit_receipt_pdf(ctx, charge_res[..], out) } {
        return wf.fail(db, "receipt_failed");
    }
    return wf.complete(db, receipt_res[..]);
}
```

- 下一篇：[kboot-workflow · 零丢唤醒原子信号与持久化休眠](kboot-workflow-signals-saga.html) · [kboot-workflow · 逆序 Saga 补偿与崩溃恢复](kboot-workflow-compensation.html)
- 教材配套：[第 8 章 · 记忆化工作流、原子信号与逆序 Saga](../tutorial/ch08-workflows-saga.html)
