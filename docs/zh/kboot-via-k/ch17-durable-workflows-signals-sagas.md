# 第 17 章 · 记忆化工作流、六步原子信号协议、Saga 补偿与 AI 预算守卫

跨分钟乃至跨周的长业务流程（KYC 审核、多行资金清算、自主 AI Agent 编排）必然跨越多次进程重启与发版。`kboot-workflow` 将脆弱的分布式编排转化为可确定性重放的纯 K 函数，并依托数据库即时写锁消除经典并发竞态。

---

## 17.1 记忆化步骤检查点（`wf_step`）

每次调用 `kboot_workflow::wf_step(db, workflow_id, step_key, body)`（`packages/kboot-workflow/kboot_workflow.k:141`）都会先查 `_kboot_workflow_steps(workflow_id, step_key)`：首次执行后将 JSON 结果原子落盘；崩溃重启重放时直接返回历史结果并跳过 `body`，杜绝重复扣款或重发通知。

---

## 17.2 终结丢失唤醒：六步 `BEGIN IMMEDIATE` 协议（`WorkflowSignal.tla`）

在双进程并发（进程 1 跑工作流、进程 2 收外部回调）下，“先查后挂起”必然在微秒间隙丢失唤醒导致工作流永久沉睡。`kboot_workflow::wf_wait_signal_checked`（`kboot_workflow.k:254-345`）在单次写事务内以 `BEGIN IMMEDIATE` 串行化双方并依次完成六步：
1. **补偿禁入检查**：`wf_is_step_compensated` 发现步骤已被 Saga 补偿则报错 `wf_step_compensated`；
2. **记忆化回放**：`wf_load_step` 命中历史检查点则直接返回；
3. **终态不可变**：查询 `_kboot_workflows.status`，拒绝向 `'completed'`/`'failed'` 终态消费信号；
4. **FIFO 查找最早未消费信号**：`ORDER BY created_at_ms ASC LIMIT 1`；
5. **带围栏 CAS 消费与唤醒**：执行 `UPDATE _kboot_workflow_signals SET consumed = 1 WHERE id = ? AND consumed = 0` 并校验 `sqlite_changes == 1`，同步落盘步骤检查点并置工作流为 `'running'`；
6. **原子挂起**：仅当确认无未消费信号时，在同一事务内切换为 `status = 'waiting_signal'` 后提交。

异步入口 `await kboot_workflow::wf_wait_signal_async(...)`（`kboot_workflow.k:1190`）协作让出调度器（`NoLostWakeup`、`ExactlyOnceSignalConsume`）。

---

## 17.3 幂等逆序 Saga 补偿与 AI 预算上限（`WorkflowBudgetCancel.tla`）

当第 3 步失败时，按逆序（`2 -> 1`）执行补偿并以 `kboot_workflow::wf_mark_compensated`（`kboot_workflow.k:173`）持久化幂等标记——即便补偿中途进程崩溃重启也绝不重复退款：

```k
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "charge_card") {
    let _ = refund_card_payment(payment_id[..]);
}
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "reserve_inventory") {
    let _ = release_inventory_hold(hold_id[..]);
}
```

对于自主 AI Agent 循环，`kboot_workflow::wf_budget_charge`（`kboot_workflow.k:755`）按 `step_key` 幂等记账并硬拦截超预算步骤，`using var run = kboot_workflow::WorkflowRunGuard`（`kboot_workflow.k:1150`）确保取消后确定性收敛至 `'cancelled'`（`BudgetCeilingNeverExceeded`、`IdempotentStepCharge`）。

---

下一章：**[第 18 章 · 双代际熔断器、64B 令牌桶、幂等键与 `WsHub` FD 围栏 →](ch18-mesh-breakers-bulkheads-realtime.md)**
