# `kboot-workflow`：幂等逆序 Saga 补偿与崩溃恢复

> **源码位置**：`packages/kboot-workflow/kboot_workflow.k`（L124–L188, L645–L681）  
> **核心职责**：跨多个外部服务或资金账户的长事务无法使用单一数据库 `ROLLBACK` 回滚；`kboot-workflow` 提供步骤级补偿状态追踪，确保正向步骤失败或审批拒绝时严格按**逆序**执行且**至多补偿一次**（即使补偿中途进程崩溃也能安全重入）。

## 1. Saga 补偿 API 参考

| 函数 / `WorkflowHandle` 方法 | 签名 | 返回值与幂等保障 |
| :--- | :--- | :--- |
| `wf_is_step_compensated` | `wf_is_step_compensated(db, wf_id, step_key) -> i32` | 返回 `1` 表示该步骤已补偿，`0` 表示尚未补偿，`-1` 表示步骤不存在 |
| `wf_mark_compensated` / `wf.compensate` | `wf_mark_compensated(db, wf_id, step_key) -> bool` | 原子将步骤状态标记为 `'compensated'`；首次成功返回 `true`，重复调用返回 `false` 防止双倍退款 |

## 2. 严格逆序幂等补偿模式（防止崩溃重放双倍退款）

假设支付流程按顺序执行了 3 个正向步骤：`hold_balance` -> `lock_fx_rate` -> `bank_wire`。当 `bank_wire` 失败时，必须按 **严格逆序** 补偿 `lock_fx_rate` 再补偿 `hold_balance`，且每一步补偿前检查 `wf_is_step_compensated`：

```k
fn compensate_payout_saga(db: const Db&, ctx: PayoutCtx&, wf_id: const u8[:],
                          fx_out: const u8[:], hold_out: const u8[:]) {
    // 逆序步骤 1：先释放汇率锁（仅当尚未补偿时执行）
    if fx_out.len > 0 && kboot_workflow::wf_is_step_compensated(db, wf_id, "lock_fx_rate") == 0 {
        release_fx_quote(ctx, fx_out);
        let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "lock_fx_rate");
    }
    // 逆序步骤 2：再解冻商户余额
    if hold_out.len > 0 && kboot_workflow::wf_is_step_compensated(db, wf_id, "hold_balance") == 0 {
        release_merchant_hold(ctx, hold_out);
        let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "hold_balance");
    }
}
```

## 3. 崩溃恢复演练（Crash-Replay 完整推演）

设想 `compensate_payout_saga` 在解冻完 `lock_fx_rate` 并调用 `wf_mark_compensated(..., "lock_fx_rate")` 后、尚未解冻 `hold_balance` 前进程被 `SIGKILL` 强杀：
1. 重启后工作流调度器重新调用 `dispatch_workflow(db, ctx, wf_id)`。
2. 正向步骤 `hold_balance` 与 `lock_fx_rate` 命中 `_kboot_workflow_steps` 记忆化缓存，立即返回历史 `hold_out` / `fx_out`（零副作用）。
3. 再次进入 `compensate_payout_saga`：
   - `wf_is_step_compensated(..., "lock_fx_rate") == 1` -> **自动跳过，不重复释放汇率锁**。
   - `wf_is_step_compensated(..., "hold_balance") == 0` -> **继续完成余额解冻并标记 compensated**。
4. 最后调用 `wf_fail(db, wf_id, "bank_wire_failed")` 结束整个工作流！

- 上一篇：[kboot-workflow · 零丢唤醒原子信号与休眠](kboot-workflow-signals-saga.html)
- 实战项目：[examples/payout_saga/](../../../examples/payout_saga/tests/test_payout_saga.k.html)
