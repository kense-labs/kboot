# `kboot-workflow`：零丢唤醒原子信号（`WorkflowSignal.tla`）与持久化休眠

> **源码位置**：`packages/kboot-workflow/kboot_workflow.k`（L189–L527）  
> **形式化验证**：`specs/tla/WorkflowSignal.tla`（NoLostWakeup · SignalConsumedAtMostOnce）  
> **核心职责**：解决并发工作流中最致命的“信号检查与挂起竞态（Check-Then-Park Lost Wakeup）”，并提供零线程占用的跨天持久化休眠原语 `wf_sleep`。

## 1. 信号交接与持久化休眠 API 参考

| 函数 / `WorkflowHandle` 方法 | 签名 | 原子性与并发语义 |
| :--- | :--- | :--- |
| `wf_deliver_signal` | `wf_deliver_signal(db, wf_id, signal_name, payload_json) -> DomainError` | 在数据库事务内写入 `_kboot_workflow_signals`；若工作流正在等待该信号，原子将状态从 `"waiting_signal"` 恢复为 `"running"` 唤醒执行 |
| `wf_wait_signal_checked` / `wf.wait_signal` | `wf_wait_signal_checked(db, wf_id, step_key, signal_name, payload_out&) -> bool, DomainError` | **推荐生产用法**：在单事务内原子检查已记忆化结果或未消费信号；命中则标记 `consumed=1` 并返回 `true`，未命中则原子停泊至 `"waiting_signal"` 并返回 `false` |
| `wf_wait_signal_step` / `wf_wait_signal` | `wf_wait_signal(db, wf_id, signal_name, payload_out&) -> bool` | 轻量布尔包装（省略 `DomainError` 检查） |
| `wf_sleep` / `wf.sleep` | `wf_sleep(db, wf_id, sleep_key, wake_at_ms, now_ms) -> bool` | 未到达 `wake_at_ms` 时原子将工作流置为 `"sleeping"` 并记录唤醒时间（零线程阻塞）；到期重放时直接返回 `true` |
| `wf_wake_due_sleepers` | `wf_wake_due_sleepers(db, now_ms) -> i64` | 批量将 `wake_at_ms <= now_ms` 的 `"sleeping"` 工作流唤醒为 `"running"`（`kboot::maintenance_tick` 自动调用） |

## 2. 两种并发到达顺序的完整证明

```
场景 A（信号先到，工作流后等待）：
  1. Webhook 调 wf_deliver_signal(db, wf_id, "kyc.ok", payload) -> 写入 consumed=0 记录
  2. 工作流执行到 wf_wait_signal_checked -> 同事务消费该记录、置 consumed=1、记忆化到 step_key -> 返回 true 继续执行

场景 B（工作流先等待，信号后到）：
  1. 工作流执行到 wf_wait_signal_checked -> 同事务确认无信号、置状态 waiting_signal -> 返回 false 挂起
  2. Webhook 调 wf_deliver_signal -> 同事务写入信号并置状态 running -> 调度器再次 dispatch_workflow 消费推进
```

由于两侧都在同一个串行数据库事务中操作，**绝不会出现**“工作流刚查完没信号，Webhook 刚好写入但没唤醒，随后工作流永久沉睡”的 Lost Wakeup！

## 3. 审批 + 冷静期休眠双原语组合示例

```k
var kyc_payload: u8[>..] = [];
let got, serr = kboot_workflow::wf_wait_signal_checked(db, wf_id, "wait_kyc", "kyc.decision", kyc_payload);
if !serr.is_ok() { return serr; }
if !got { return kboot_ddd::ok_err(); } // 安全挂起等待外部 Webhook 投递信号

// 审批通过后再静默等待 24 小时冷静期（不占用任何线程）
let wake_at = kboot_ddd::now_ms() + 86400000;
if !kboot_workflow::wf_sleep(db, wf_id, "cool_down_24h", wake_at, kboot_ddd::now_ms()) {
    return kboot_ddd::ok_err();
}
```

- 上一篇：[kboot-workflow · @WorkflowDef 与记忆化步骤](kboot-workflow.html)
- 下一篇：[kboot-workflow · 逆序 Saga 补偿与崩溃恢复](kboot-workflow-compensation.html)
