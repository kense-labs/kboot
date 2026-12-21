# 第 17 章 · 记忆化工作流、六步原子信号协议、Saga 补偿与 AI 预算守卫

跨分钟乃至跨周的长业务流程（KYC 审批、跨行资金清算、多轮 AI Agent 编排）必须跨越多次进程重启。在 SQLite/PostgreSQL 上实现这类引擎必须攻克两个极隐蔽的底层并发陷阱：**`BEGIN DEFERRED` 锁升级死锁（`busy_timeout` 完全失效！）** 与 **跨进程信号丢失唤醒**。本章逐层拆解 `kboot-workflow` 的工程解法。

---

## 17.1 为什么 `BEGIN DEFERRED` 锁升级会直接绕过 `busy_timeout`

许多开发者配置了 `PRAGMA busy_timeout = 5000` 就以为并发写者会和平排队等待 5 秒。在默认的 `BEGIN DEFERRED` 事务下，这一假设是**错误的**：

```
连接 A (BEGIN DEFERRED)                    连接 B (BEGIN DEFERRED)
  SELECT ...（获取 SHARED 读锁）              SELECT ...（获取 SHARED 读锁）
  UPDATE ...（请求升级为 RESERVED 写锁）       UPDATE ...（请求升级为 RESERVED 写锁）
     │                                          │
     └─► SQLite 检测到双向锁升级死锁！
         直接 0 ms 立即返回 SQLITE_BUSY（完全绕过 busy_timeout！）
```

双方都持有旧读快照且都在等对方放锁，继续等待毫无意义，SQLite 只能立刻抛错。**KBoot 的解法（`db_begin` -> `BEGIN IMMEDIATE`）**：在事务伊始就申请 `RESERVED` 写锁，使并发写者平滑进入 `busy_timeout` 队列排队，零锁升级死锁，同时保证 `wf_wait_signal_checked` 读到的状态永远是线性化最新快照。

---

## 17.2 记忆化检查点（`wf_step`）与完整资金清算 Saga 示例

每次调用 `kboot_workflow::wf_step(db, workflow_id, step_key, body)`（`kboot_workflow.k:141`）都会先查 `_kboot_workflow_steps(workflow_id, step_key)`：首次执行后将 JSON 结果原子落盘，崩溃重放时直接返回快照并跳过 `body`，保证外部扣款与记账至多执行一次。

```k
let wf_id, serr = kboot_workflow::wf_start(db, "payout.disburse", org_id[..], payload_json[..]);
if !serr.is_ok() { return serr; }

using var run = kboot_workflow::WorkflowRunGuard { db: db, workflow_id: wf_id, active: true };

// 步骤 1：预留资金（记忆化，重启绝不重复冻结）
var hold_json: u8[>..] = [];
let e1 = kboot_workflow::wf_step(db, wf_id[..], "reserve_funds", hold_json) {
    return reserve_merchant_funds(db, order_id[..]);
};
if !e1.is_ok() { return e1; }

// 步骤 2：异步等待外部 KYC 回调信号（零丢失唤醒）
var sig_payload: u8[>..] = [];
let got_sig, e2 = await kboot_workflow::wf_wait_signal_async(db, wf_id[..], "kyc.approved", sig_payload, 30000);
if !got_sig || !e2.is_ok() {
    // 逆序 Saga 补偿：即使补偿中途崩溃重启，wf_mark_compensated 保证绝不重复解冻！
    if kboot_workflow::wf_mark_compensated(db, wf_id[..], "reserve_funds") {
        let _ = release_merchant_funds(db, order_id[..]);
    }
    return e2;
}

let _ = kboot_workflow::wf_complete(db, wf_id[..], "{\"status\":\"disbursed\"}");
run.active = false;
```

---

## 17.3 终结丢失唤醒：六步原子信号协议（`WorkflowSignal.tla`）

跨双进程下，“先查信号表 → 见无信号 → 切 `'waiting_signal'`”必在微秒间隙丢失唤醒。`kboot_workflow::wf_wait_signal_checked`（`kboot_workflow.k:254-345`）在单次 `BEGIN IMMEDIATE` 写事务内顺序完成六步：
1. **补偿禁入检查**：`wf_is_step_compensated` 发现步骤已被 Saga 补偿则报错 `wf_step_compensated`；
2. **记忆化回放**：`wf_load_step` 命中历史检查点则立即返回；
3. **终态不可变**：查询 `_kboot_workflows.status`，对 `'completed'`/`'failed'` 拒绝消费新信号；
4. **FIFO 查最早未消费信号**：`ORDER BY created_at_ms ASC LIMIT 1`；
5. **带围栏 CAS 消费与唤醒**：执行 `UPDATE _kboot_workflow_signals SET consumed = 1 WHERE id = ? AND consumed = 0` 并校验 `sqlite_changes == 1`，落盘步骤检查点并置工作流为 `'running'`；
6. **原子挂起**：仅当确认零未消费信号时，在同一事务内切换 `status = 'waiting_signal'` 后提交（`NoLostWakeup`、`ExactlyOnceSignalConsume`）。

---

## 17.4 AI / Agent 预算硬上限与取消安全（`WorkflowBudgetCancel.tla`）

自主 AI Agent 工作流面临死循环烧光 LLM 预算的风险。`kboot_workflow::wf_budget_charge(db, workflow_id, step_key, units, max_budget)`（`kboot_workflow.k:755`）按 `step_key` 幂等扣减，一旦 `spent + units > max_budget` 即刻 Fail-Closed 拦截；`WorkflowRunGuard.dispose()` 在取消时确定性收敛至 `'cancelled'`（`BudgetCeilingNeverExceeded`、`IdempotentStepCharge`）。

---

下一章：**[第 18 章 · 双代际熔断器、64B 令牌桶、幂等键与 `WsHub` FD 围栏 →](ch18-mesh-breakers-bulkheads-realtime.md)**
