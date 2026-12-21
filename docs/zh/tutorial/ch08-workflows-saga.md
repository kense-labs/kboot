# 第 8 章：记忆化工作流、零丢唤醒信号与逆序 Saga 补偿

> 本章目标：使用 `kboot-workflow` 构建跨小时、跨天、抗进程崩溃的长生命周期业务编排——理解 `@WorkflowDef` 与记忆化 `wf_step` 如何保证外部扣款绝不重放，掌握 `wf_wait_signal_checked` + `wf_deliver_signal` 的原子防丢唤醒机制（`WorkflowSignal.tla`），并落地带幂等逆序补偿的支付 Saga。

## 8.1 队列 vs 工作流：何时该用 `kboot-workflow`

- **短耗时、无外部等待的单步任务**（发邮件、生成缩略图、同步索引）：用 `kboot-queue`。
- **多步骤、需等待人工审批/外部 Webhook 回调/跨天休眠、失败时需回滚已执行步骤的业务流**（跨境打款 Payout、退款风控审批、入职流程、合同签署）：用 `kboot-workflow`。

KBoot 的工作流引擎完全内嵌在你的应用二进制与业务数据库中，**无需部署 Temporal / Cadence 独立集群**。

## 8.2 `@WorkflowDef` 与记忆化 `wf_step`：崩溃重放永不二次扣款

核心原理是**确定性重放 + 步骤级持久化记忆化（Memoization）**：
- 每次调用 `kboot_workflow::wf_step(db, wf_id, "reserve_funds", out_buf) { out => ... }` 时，引擎先查询 `_kboot_workflow_steps(workflow_id, step_key)`。
- **若已存在完成记录**：直接将历史 `result_json` 填回 `out_buf` 并返回 `true`，**彻底跳过代码块内的副作用**！
- **若首次执行**：执行尾随代码块，返回 `true` 时持久化结果；返回 `false` 时保留未完成状态，可重试或转入补偿。

```k
@WorkflowDef("payout.disburse", 1)
async fn kboot_workflows::disburse_payout(
    db: Db,
    ctx: const PayoutCtx&,
    wf_id: const u8[:]
) -> DomainError {
    // 1. 记忆化步骤：锁定商户余额（进程崩溃重启重放时直接命中缓存，绝不二次扣款）
    var hold_out: u8[>..] = [];
    let held_ok = kboot_workflow::wf_step(db, wf_id, "hold_balance", hold_out) { out =>
        reserve_balance(ctx, out) // 返回 bool：true=成功并落库，false=失败
    };
    if !held_ok {
        return kboot_workflow::wf_fail(db, wf_id, "hold_balance_failed");
    }

    // 2. 等待外部风控/人工审批信号（零丢唤醒原子检查）
    var sig_payload: u8[>..] = [];
    let got_sig, sig_err = kboot_workflow::wf_wait_signal_checked(
        db, wf_id, "wait_kyc", "kyc.decision", sig_payload
    );
    if !sig_err.is_ok() { return sig_err; }
    if !got_sig {
        // 信号尚未到达，工作流已原子切换为 waiting_signal 并安全挂起
        return kboot_ddd::ok_err();
    }

    // 3. 若审批拒绝，执行幂等逆序 Saga 补偿
    if find(sig_payload, "\"approved\":false") >= 0 {
        if kboot_workflow::wf_is_step_compensated(db, wf_id, "hold_balance") == 0 {
            release_balance(ctx, hold_out[..]);
            let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "hold_balance");
        }
        return kboot_workflow::wf_fail(db, wf_id, "kyc_rejected");
    }

    // 4. 审批通过，执行最终银行出款并完结工作流
    var bank_out: u8[>..] = [];
    let paid_ok = kboot_workflow::wf_step(db, wf_id, "bank_transfer", bank_out) { out =>
        send_bank_wire(ctx, out)
    };
    if !paid_ok {
        // 出款失败同样触发幂等逆序补偿
        if kboot_workflow::wf_is_step_compensated(db, wf_id, "hold_balance") == 0 {
            release_balance(ctx, hold_out[..]);
            let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "hold_balance");
        }
        return kboot_workflow::wf_fail(db, wf_id, "bank_transfer_failed");
    }
    return kboot_workflow::wf_complete(db, wf_id, bank_out[..]);
}
```

## 8.3 为什么 `WorkflowSignal.tla` 彻底消灭了“信号丢唤醒”

并发工作流中最臭名昭著的 Bug 是 **Check-Then-Park 竞态**：
1. 线程 A 检查信号表，发现 `"kyc.decision"` 还没到；
2. 线程 B 在此时刻收到外部 Webhook，插入信号并尝试唤醒 `waiting_signal` 的工作流（但线程 A 还没把状态改为 `waiting_signal`，于是 B 什么也没唤醒）；
3. 线程 A 将工作流状态改为 `waiting_signal` 并退出——从此该工作流永远沉睡！

`kboot-workflow` 在 `wf_wait_signal_checked` 与 `wf_deliver_signal` 两侧都通过 SQLite/PG 串行写事务实现了原子交接：
- **先到信号后等待**：`wf_deliver_signal` 把信号写入 `_kboot_workflow_signals`；随后 `wf_wait_signal_checked` 在同一事务内发现未消费信号，直接标记 `consumed=1` 并记忆化为步骤结果，立即推进。
- **先等待后到信号**：`wf_wait_signal_checked` 原子置状态为 `waiting_signal`；随后 `wf_deliver_signal` 写入信号并原子将工作流重新置为 `running` 唤醒调度器。

`specs/tla/WorkflowSignal.tla` 穷举验证了 `NoLostWakeup` 与 `SignalConsumedAtMostOnce` 两大核心不变量！

## 8.4 持久化定时休眠与 `WorkflowHandle` 流畅语法

需要“等待 72 小时若用户未确认则自动取消”时，使用 `wf_sleep`（不要阻塞线程 `sleep()`！）：

```k
let wf = kboot_workflow::wf_handle(wf_id);
// 若未到 wake_at_ms，工作流原子休眠；serve_app 周期调用 wf_wake_due_sleepers 唤醒
if !wf.sleep(db, "cooling_period", 72 * 3600 * 1000, kboot_ddd::now_ms()) {
    return kboot_ddd::ok_err();
}
```

并发派发工作流时，可配合 `wf_acquire_lease` / `wf_release_lease` 保证同一 `workflow_id` 在任意时刻最多只有一个节点在重放推进。

## 8.5 动手练习

1. 运行实战项目 `cd examples/payout_saga && k test --locked`，并阅读 [examples/payout_saga/tests/test_payout_saga.k](../../../examples/payout_saga/tests/test_payout_saga.k.html) 验证“先发信号后等待”与“先等待后发信号”两种顺序。
2. 扩展 `disburse_payout`，在 `hold_balance` 之后增加一个记忆化步骤 `lock_fx_rate`，并在拒绝分支实现先释放汇率锁、再释放余额锁的严格逆序补偿。

- 上一章：[第 7 章 · 持久化队列、租约围栏、父子链与 Cron](ch07-queues-cron.html)
- 下一章：[第 9 章 · 微服务网格、熔断幂等与 5 进程 kboot dev 集群](ch09-mesh-cluster.html)
- 延伸参考：[kboot-workflow 记忆化步骤](../packages/kboot-workflow.html) · [kboot-workflow 原子信号与休眠](../packages/kboot-workflow-signals-saga.html) · [kboot-workflow 逆序 Saga 补偿](../packages/kboot-workflow-compensation.html)
