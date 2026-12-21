# 第四卷 · 持久化队列、Saga 工作流与微服务弹性网格

第三卷剖析了单服务内的 ACID 持久化与多租户隔离。本卷进入异步任务执行与跨服务故障域：拆解 `kboot-queue` 如何用 `lease_epoch` 阻断僵尸 Worker 并通过 `task_scope()` 优雅排空协程池；`kboot-workflow` 如何以六步原子事务根治信号丢失唤醒并保障逆序 Saga 补偿幂等；以及 `kboot-mesh` 与 `kboot-realtime` 如何用双代际熔断器、取消安全舱壁、单缓存行毫令牌桶、围栏幂等键和 `conn_gen` 围栏守护分布式一致性。

---

## 第 13 章 · ACID 持久化队列、僵尸围栏与 `task_scope()` 协程池

### 13.1 事务内入队与唯一去重（`enqueue` / `enqueue_unique`）

当业务把订单写进关系数据库、再把异步任务推向独立 Redis 队列时，两次写操作之间的任何崩溃都会造成“订单回滚但任务发出”或“订单已付但回执永不发送”的脑裂。

`kboot-queue` 将 `_kboot_jobs` 直接建在与业务聚合相同的数据库中。在命令处理器的 `using var tx = kboot_orm::tx_guard_begin(ctx.db)` 内调用 `kboot_queue::enqueue`（`packages/kboot-queue/kboot_queue.k:89`）或 `kboot_queue::enqueue_unique`（`kboot_queue.k:105`），业务行与任务行同生共死；`enqueue_unique` 还会基于 `unique_key` 对未终结任务去重，防止重复 Webhook 入队多份相同任务。

### 13.2 单调 `lease_epoch` 僵尸围栏（`JobQueueLease.tla`）

所有基于租约的队列都必须直面停顿 Worker 的交错时序：

```
t = 0s   Worker A 领取 #42 -> status='running', lease_epoch=1, lease_until=30s
t = 31s  Worker A 卡在慢速外部 API 调用中，租约到期。
         reclaim_expired_leases 将 #42 重置回 status='pending'。
t = 32s  Worker B 领取 #42 -> status='running', lease_epoch=2, lease_until=62s。
t = 33s  Worker A 恢复执行，试图把 #42 标为已完成（或失败重试！）。
```

若无代际围栏，Worker A 的无条件 `UPDATE` 会把正在由 Worker B 执行的任务标为完成或再次触发重试，甚至让批次完成计数重复加一。KBoot 每次领取任务都会递增 `lease_epoch`，且 `kboot_queue::job_lease_complete`（`kboot_queue.k:1069`）与 `kboot_queue::job_lease_fail`（`kboot_queue.k:1081`）强制附加围栏条件：

```sql
UPDATE _kboot_jobs
SET status = 'completed', completed_at_ms = ?, updated_at_ms = ?
WHERE id = ? AND status = 'running' AND lease_epoch = ?
```

Worker A 带着过期的 `lease_epoch = 1` 回来时 `sqlite_changes == 0`，写入直接失效返回 `false`（`JobQueueLease.tla`：`BatchCountAtMostOne`、`SingleActiveOwner`、`AttemptsBounded`）。

### 13.3 父子任务链原子交接（`JobChainHandoff.tla`）

多阶段流水线（`视频转码 -> 生成缩略图 -> 通知用户`）通过 `kboot_queue::enqueue_chain_next`（`kboot_queue.k:157`）编排。子任务入库时状态为 `'waiting_parent'`，仅当父任务带围栏完成时在同一 SQL 事务中将子任务翻转为 `'pending'`，彻底杜绝子任务偷跑或父任务崩溃后产生孤儿子任务。

### 13.4 取消安全 `JobLeaseGuard` 与有界 `task_scope()` 协程池

Worker 协程在停机或超时瞬间被取消时，若把任务留在 `'running'` 状态，必须空等 30–60 秒租约到期才能恢复。使用 `using var g = kboot_queue::job_lease_claim_using(...)`（`kboot_queue.k:1008`）后，作用域退出前若未显式 `complete`/`fail`，`dispose(g)` 会携带 `g.lease_epoch` 立即将任务归还 `'pending'`（`AsyncJobLeaseCancel.tla`）。

多并发 Worker 池由 48 字节原子 Slab `kboot_queue::WorkerPoolControl`（`kboot_queue.k:1136`：`[0]=stopping, [8]=in_flight, [16]=claimed, [24]=completed, [32]=failed, [40]=max_concurrency`）驱动 `kboot_queue::run_worker_pool`（`kboot_queue.k:1233-1280`）：

```k
task_scope() { scope =>
    loop {
        if worker_pool_is_stopping(ctrl) || is_cancelled() { break; }
        let cur_claimed = ffi::atomic_load_i64(ctrl.ptr + 16);
        if max_jobs > 0 && cur_claimed >= max_jobs { break; }

        let in_f = ffi::atomic_load_i64(ctrl.ptr + 8);
        if in_f < max_conc {
            var payload: u8[>..] = [];
            let lease = job_lease_claim_using(db, queue, kboot_ddd::now_ms(), lease_ms, payload);
            if lease.active {
                idle_polls = 0;
                var pbuf = WorkerPayloadBuf { .. };
                queue_copy_fixed(pbuf.data[..], pbuf.len, payload[..]);
                let _ = ffi::atomic_add_i64(ctrl.ptr + 16, 1);
                let _ = ffi::atomic_add_i64(ctrl.ptr + 8, 1);
                let _ = scope.spawn(worker_pool_run_slot_async(db, ctx, lease, pbuf, ctrl), max_conc);
            } else {
                idle_polls += 1;
                if (idle_polls % 10) == 0 {
                    let _, _ = reclaim_expired_leases(db, queue, kboot_ddd::now_ms());
                }
            }
        }
        var steps: i64 = 0;
        while scope.active() > 0 && steps < 8 { let _ = scope.step(); steps += 1; }
        if scope.active() > 0 { let _ = scope.wait_for(1); } else { sleep_ms(eff_poll); }
    }
    scope.join_all();   // 等待全部在途任务清零后才返回！
}
```

若需与 HTTP 服务器一起放进 `tasks::join2` 或 `tasks::timeout` 协同调度，可直接使用无借用的 `kboot_queue::run_worker_pool_async`（`kboot_queue.k:1284`）。`AsyncWorkerPoolDrain.tla` 穷举证明 `0 <= in_flight <= max_concurrency`、停机后零新领单、以及返回时在途任务必归零。

---

## 第 14 章 · 持久化工作流、六步原子信号协议与 Saga 逆序补偿

### 14.1 记忆化步骤执行（`wf_step`）

`kboot_workflow::wf_start`、`wf_step`（`packages/kboot-workflow/kboot_workflow.k:141`）与 `wf_complete` 让跨小时人工审批与外部支付编排在崩溃重启后从断点继续：`wf_step` 先查 `_kboot_workflow_steps(workflow_id, step_key)`，已完成的步骤直接返回落盘 JSON，绝不重复扣款或重发通知。

### 14.2 六步原子信号消费协议（`wf_wait_signal_checked`，`WorkflowSignal.tla`）

经典“丢失唤醒”竞态发生在“查无信号 → 外部回调抵达但见工作流尚未挂起而跳过唤醒 → 工作流随后挂起永不苏醒”的微秒间隙。`kboot_workflow::wf_wait_signal_checked`（`kboot_workflow.k:254-345`）在单次 `BEGIN IMMEDIATE` 写事务内顺序完成六道守卫：
1. **补偿禁入检查**：`wf_is_step_compensated` 发现该步骤已被 Saga 回滚则直接返回 `wf_step_compensated`；
2. **记忆化回放**：`wf_load_step` 命中历史快照则回滚只读事务并立即返回；
3. **终态不可变护栏**：查询 `_kboot_workflows.status`，对 `'completed'` 或 `'failed'` 终态工作流拒绝消费新信号（`wf_already_terminal`）；
4. **FIFO 查找最早未消费信号**：`SELECT id, payload_json FROM _kboot_workflow_signals WHERE workflow_id = ? AND signal_name = ? AND consumed = 0 ORDER BY created_at_ms ASC LIMIT 1`；
5. **带围栏 CAS 消费**：若命中，执行 `UPDATE _kboot_workflow_signals SET consumed = 1 WHERE id = ? AND consumed = 0` 并核验 `sqlite_changes == 1`，同步写入步骤检查点（`wf_save_step`）并将工作流置为 `'running'`；
6. **原子挂起**：仅当确认无任何未消费信号时，在同一事务内将工作流置为 `status = 'waiting_signal'` 后提交。

异步场景调用 `await kboot_workflow::wf_wait_signal_async(...)`（`kboot_workflow.k:1190`）协作等待，不阻塞 OS 线程（`NoLostWakeup`、`ExactlyOnceSignalConsume`）。

### 14.3 幂等逆序 Saga 补偿与 AI 预算硬上限

当第 3 步失败时，按 `2 -> 1` 逆序执行补偿，并以 `kboot_workflow::wf_mark_compensated`（`kboot_workflow.k:173`）保证崩溃重跑绝不重复退款：

```k
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "charge_card") {
    let _ = refund_card_payment(payment_id[..]);
}
if kboot_workflow::wf_mark_compensated(db, wf_id[..], "reserve_inventory") {
    let _ = release_inventory_hold(hold_id[..]);
}
```

对于自主 AI Agent 循环，`kboot_workflow::wf_budget_charge`（`kboot_workflow.k:755`）按 `step_key` 幂等记账并硬拦截超预算步骤；`using var run = kboot_workflow::WorkflowRunGuard`（`kboot_workflow.k:1150`）确保取消后的工作流确定性收敛至 `'cancelled'`（`WorkflowBudgetCancel.tla`）。

---

## 第 15 章 · 微服务弹性网格、单缓存行令牌桶与实时枢纽

### 15.1 双代际 `checkfree fn` 熔断器（`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`）

查看 `kboot_mesh::CircuitBreaker`（`packages/kboot-mesh/kboot_mesh.k:219-231`）的真实结构：

```k
struct CircuitBreaker {
    state: i32 = 0,               // 0=CB_CLOSED, 1=CB_OPEN, 2=CB_HALF_OPEN
    failure_count: i64 = 0,
    failure_threshold: i64 = 5,
    open_until_ms: i64 = 0,
    reset_timeout_ms: i64 = 10000,
    half_open_in_flight: i64 = 0,
    half_open_max_probes: i64 = 1,
    half_open_successes: i64 = 0,
    success_threshold: i64 = 2,
    half_open_epoch: i64 = 0,     // 每次 Open -> HalfOpen 严格递增
    closed_epoch: i64 = 1,        // 每次 HalfOpen -> Closed 恢复严格递增
}
```

为何必须同时拥有 **`closed_epoch`** 与 **`half_open_epoch`**？
1. **拦截上一轮 `Closed` 的迟到超时**：请求 #1 在 `closed_epoch = 1` 进入后卡顿 15 秒，期间熔断器已经历 `Open -> HalfOpen -> Closed(closed_epoch = 2)` 恢复健康。此时请求 #1 迟到上报失败，`cb_record_failure_token`（`kboot_mesh.k:368`）核验 `admitted_epoch == cb.closed_epoch` 失败并直接忽略，避免刚恢复的服务被历史僵尸超时瞬间再次打断；
2. **拦截上一轮 `HalfOpen` 探针迟到回调**：`cb_record_success_token`（`kboot_mesh.k:320`）与 `cb_record_failure_token` 同样核验 `admitted_epoch == cb.half_open_epoch`；
3. **底层工程细节**：`cb_allow_token` / `cb_record_success_impl` / `cb_record_failure_impl` 均为编译器证明的 **`checkfree fn`**，使用防溢出的 `kboot_orm::orm_sat_exp_ms` 计算熔断截止时间，并以 8 字节对齐 CAS 自旋锁保护；配合 `tasks::timeout` 中的 `using` 守卫（`AsyncFanoutTimeout.tla`），取消探针必释放 `half_open_in_flight` 槽位，杜绝熔断器永久卡死在 `HalfOpen`。

### 15.2 取消安全舱壁隔离（`AsyncBulkheadIsolation.tla`）

`kboot_mesh::Bulkhead`（`kboot_mesh.k:2042`）占用 56 字节原子 Slab（`[0]=lock, [8]=max_conc, [16]=in_flight, [24]=waiters, [32]=rejected, [40]=closed, [48]=gen`）。`using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms);`（`kboot_mesh.k:2165`）非阻塞排队并严守 `0 <= in_flight <= max_conc`，遭遇取消或早退时 `BulkheadPermit.dispose()` 必归还许可（`NoPermitLeakOnCancel`）。

### 15.3 单 CPU 缓存行 `TokenBucket` 与 Full-Jitter 退避（`TokenBucketLimiter.tla`）

`kboot_mesh::TokenBucket`（`kboot_mesh.k:2327-2440`）刚好塞进**一块 64 字节（8 × `i64`）单 CPU 缓存行**：

```
偏移    字段              用途
[0]     lock              自旋 64 次后 sleep_ms(0) 让出的 CAS 锁
[8]     capacity_milli    capacity * 1000（整数毫令牌，零浮点舍入漂移）
[16]    refill_per_sec    每秒令牌数（数值上恰好等于每毫秒毫令牌数！）
[24]    tokens_milli      当前余额，严格钳位在 [0, capacity_milli]
[32]    last_refill_ms    上次补充的单调毫秒时间戳
[40]    total_consumed    累计放行令牌数（守恒统计）
[48]    total_rejected    累计拒绝次数
[56]    closed            dispose() 置位的 Fail-Closed 标志
```

因为 `1 token/sec == 1 milli-token/ms`，`tb_refill_locked`（`kboot_mesh.k:2363-2376`）补充余额全程**零除法、零浮点运算**，且乘法前把 `elapsed_ms` 饱和截断至 `1,000,000` 毫秒，彻底消除长空闲后的 `i64` 乘法溢出。

重试侧使用 `kboot_mesh::retry_delay_jitter_ms(policy, attempt_idx, seed)`（`kboot_mesh.k:2449`）在 `[0, min(max_delay_ms, base_delay_ms * 2^attempt_idx)]` 上均匀采样（指数倍增带 `ceil >= cap / 2` 防溢出），将故障恢复后的重试洪峰平滑打散。

### 15.4 跨进程 `Idempotency-Key` 与原子 KMQ 流消费偏移

- **代际围栏幂等键（`IdempotencyInbox.tla`）**：支付与 Webhook 接口调用 `kboot_mesh::idempotency_begin_fenced`（`kboot_mesh.k:559`）：同键同体在完成后重放原响应；同键**异体**立即报 `409 Conflict`；落盘调用 `kboot_mesh::idempotency_complete_fenced`（`kboot_mesh.k:578`）核验 `lease_epoch`，防止超时旧进程覆写新请求结果。
- **原子流偏移（`StreamConsumerOffset.tla`）**：`kboot_mesh::kmq_http_produce_async` / `kmq_http_poll_async` 配合 `kboot_mesh::stream_consume_atomic`（`kboot_mesh.k:876`），在同一 SQL 事务内更新领域状态与 `_kboot_stream_offsets`，崩溃既不丢消息也不重复执行副作用。

### 15.5 `WsHub` 代际围栏防 POSIX FD 复用误杀（`WsHubLifecycle.tla`）

OS 内核会在套接字关闭后毫秒级复用同一个最小整数 `fd`。若后台广播或租户踢人协程只按原始 `sock` 整数关闭连接，极易把刚连入的新用户误杀断连。`kboot_realtime::WsHub`（`kboot_realtime.k:1045-1297`）在 `ws_hub_subscribe_gen` 时分配全局单调 `conn_gen: i64`，`ws_hub_close_client_fenced(hub, sock, conn_gen)` 与 `ws_hub_revoke_tenant_actor` 在锁内同时校验 `(sock, conn_gen)`，彻底杜绝跨客户端 FD 误杀（`NoCrossClientFdClose`、`NoBroadcastToClosedSocket`）。

### 15.6 第四卷反模式与排障清单

| 反模式 | 故障表现 | KBoot 正解 |
| :--- | :--- | :--- |
| 不带 `(state, epoch)` 令牌直接调 `cb_record_failure` | 旧 `Closed` 代际迟到超时再次打断已恢复的链路 | 始终配对使用 `cb_allow_token` + `cb_record_success_token` / `cb_record_failure_token` |
| 不加抖动的固定指数退避（`100ms, 200ms, 400ms`） | 大批客户端同步重试引发二次雪崩 | 使用 `kboot_mesh::retry_delay_jitter_ms` 全抖动采样 |
| 异步任务按裸 `sock` 整数强关 WebSocket | 内核 FD 复用导致误杀无辜新用户连接 | 携带 `(sock, conn_gen)` 调用 `kboot_realtime::ws_hub_close_client_fenced` |
| 在事务外先查信号表再置 `'waiting_signal'` | 丢失唤醒竞态导致工作流永久挂死 | 使用 `kboot_workflow::wf_wait_signal_checked` / `wf_wait_signal_async` |
| 在 `tx_guard_commit` 之后再调用 `enqueue` | 提交与入队间崩溃导致后台任务静默丢失 | 在同一个 `using var tx` 事务内调用 `kboot_queue::enqueue` / `enqueue_unique` |

---

下一卷：**[第五卷 · 形式化验证反例取证与生产级工程化 →](part5-formal-verification-production.md)**
