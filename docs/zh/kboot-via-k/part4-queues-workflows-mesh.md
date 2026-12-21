# 第四卷 · 持久化队列、Saga 工作流与微服务弹性网格

> **第一性原理**：分布式系统总是以部分失败、延迟送达与重复投递的方式出故障。永远不要因为租约到期就假定旧 Worker 已经死去，永远不要假定信号一定在等待者挂起之后才到达，也永远不要在缺少单调围栏、有界舱壁与抖动退避的情况下发起重试或扇出。

---

## 第 13 章 · ACID 持久化队列、僵尸围栏与 `task_scope()` 协程池

### 13.1 事务内入队与唯一去重

`kboot-queue` 将任务直接落在与业务聚合相同的 SQLite3/PostgreSQL 数据库中，因此 `kboot_queue::enqueue`（`kboot_queue.k:89`）与 `kboot_queue::enqueue_unique`（`kboot_queue.k:105`）参与**同一个 `TxGuard` 事务**：订单回滚则任务从未诞生，订单提交则任务立即持久化，彻底消灭 Redis 队列与主库之间的脑裂。

### 13.2 `lease_epoch` 如何处决僵尸 Worker（`JobQueueLease.tla`）

**经典僵尸竞态**：
1. Worker A 领走 42 号任务（`lease_ms = 30000`），随后因外部 API 卡顿或 OS 调度停顿耗时 32 秒；
2. 第 31 秒租约过期，Worker B 接管 42 号任务开始执行；
3. 第 32 秒 Worker A 苏醒并执行 `UPDATE _kboot_jobs SET status = 'done' WHERE id = 42`；
4. 若无围栏，Worker A 会把仍在执行的任务标为完成，甚至上报失败触发重复重试！

**KBoot 单调代际围栏**：
- 每次领取任务都在 `UPDATE ... RETURNING` 中原子递增 `lease_epoch = lease_epoch + 1`；
- `kboot_queue::job_lease_complete`（`kboot_queue.k:1069`）与 `kboot_queue::job_lease_fail`（`kboot_queue.k:1081`）强制携带围栏条件：
  ```sql
  UPDATE _kboot_jobs SET status = 'done'
  WHERE id = ? AND status = 'running' AND lease_epoch = ?
  ```
- Worker A 带着过期的 `lease_epoch = 1` 回来时发现行已推进至 `2`，`sqlite_changes == 0`，僵尸写操作被静默拒之门外（`JobQueueLease.tla`：`NoStaleWorkerMutation`、`AtMostOneActiveEpoch`）。

### 13.3 父子任务链原子交接（`JobChainHandoff.tla`）

多阶段流水线（`resize_image` → `run_ocr` → `index_search`）使用 `kboot_queue::enqueue_chain_next`（`kboot_queue.k:157`）。子任务初始处于 `'waiting_parent'`，仅当父任务带围栏完成时在同一 SQL 事务中原子翻转为 `'pending'`，彻底避免子任务偷跑或父死子孤（`ChildNeverRunsBeforeParentDone`）。

### 13.4 取消安全 `JobLeaseGuard` 与有界 `run_worker_pool_async`

若 Worker 协程在停机或超时瞬间被取消，直接丢弃任务会让它死锁在 `'running'` 状态白白空等 30 秒租约到期：
- **`using var guard = kboot_queue::job_lease_claim_using(...)`（`kboot_queue.k:1008`）**：作用域退出前未显式调用 `job_lease_complete` 或 `job_lease_fail` 时，`JobLeaseGuard.dispose()` 自动携带 `lease_epoch` 将任务归还 `'pending'`，毫秒级交给健康节点续跑（`AsyncJobLeaseCancel.tla`：`NoOrphanRunningLeaseAfterCancel`）。
- **结构化并发协程池（`AsyncWorkerPoolDrain.tla`）**：`kboot_queue::WorkerPoolControl`（`kboot_queue.k:1136`）搭配 `kboot_queue::run_worker_pool`（`kboot_queue.k:1233`）与 `kboot_queue::run_worker_pool_async`（`kboot_queue.k:1284`）：
  - 在单个 `task_scope()` 内派生至多 `concurrency` 个 Worker 协程；
  - 原子 `in_flight` 计数器严格守恒 `0 <= in_flight <= concurrency`；
  - 收到 `SIGTERM` 将 `stop_requested` 置 `true`：空闲协程立即退出不再领新单，在途协程跑完或借 `JobLeaseGuard` 干净回退后协程池才返回（`DrainImpliesZeroInFlight`、`NoClaimAfterStop`）。

---

## 第 14 章 · 持久化工作流、零丢唤醒信号与 Saga 逆序补偿

### 14.1 记忆化步骤执行（`wf_step`）

持久化工作流（`kboot_workflow::wf_start` / `wf_step` / `wf_complete`）让跨越数小时人工审批或多次发版重启的长流程像普通顺序代码一样编写：
- 每次调用 `kboot_workflow::wf_step(db, workflow_id, step_key, body)`（`kboot_workflow.k:141`）先查 `_kboot_workflow_steps(workflow_id, step_key)`；
- 若历史运行已完成该步骤，直接回放落盘 JSON 结果，**绝不重复执行 `body`**（零重复扣款、零重复发信）；
- 仅未执行步骤会运行 `body` 并原子落盘结果。

### 14.2 终结经典的“信号丢失唤醒”竞态（`WorkflowSignal.tla`）

**灾难时序**：支付回调恰好在工作流刚查完“信号到了吗？（未到）”且尚未把自己置为 `'waiting_signal'` 的微秒间隙抵达。回调误以为工作流没在等而放弃唤醒，工作流随后挂起并永久死等。

**KBoot 原子 `BEGIN IMMEDIATE` 协议（`kboot_workflow::wf_wait_signal_checked`，`kboot_workflow.k:254`）**：
1. 信号写入方与等待方均获取即时写锁（`BEGIN IMMEDIATE`）串行化该临界区；
2. `wf_wait_signal_checked` 在锁内查 `_kboot_workflow_signals` 是否已有未消费信号：
   - **已先到**：原地置 `consumed = 1` 直接取走负载，绝不挂起；
   - **尚未到**：在提交前原子将工作流状态切换为 `'waiting_signal'`；
3. 写入方则在同事务写入信号并唤醒处于 `'waiting_signal'` 的工作流；
4. 异步场景调用 `await kboot_workflow::wf_wait_signal_async(...)`（`kboot_workflow.k:1190`）协作让出调度器（`WorkflowSignal.tla`：`NoLostWakeup`、`ExactlyOnceSignalConsume`）。

### 14.3 幂等逆序 Saga 补偿与 AI 预算守卫

- **逆序 Saga 补偿**：步骤 1（扣库存）、步骤 2（扣款）成功后步骤 3 失败，工作流严格逆序（`2 → 1`）执行补偿，并用 `kboot_workflow::wf_mark_compensated(db, workflow_id, step_key)`（`kboot_workflow.k:173`）持久化幂等标记——即便补偿中途进程崩溃重启，也绝不重复退款。
- **AI / Agent 预算围栏（`WorkflowBudgetCancel.tla`）**：自主 Agent 工作流存在死循环烧光 LLM 预算的风险。`kboot_workflow::wf_budget_charge`（`kboot_workflow.k:755`）按 `step_key` 幂等扣减并强制单流上限，搭配 `using var run = kboot_workflow::WorkflowRunGuard`（`kboot_workflow.k:1150`）在超支或取消时确定性收敛至 `'cancelled'`（`BudgetCeilingNeverExceeded`、`IdempotentStepCharge`）。

---

## 第 15 章 · 微服务弹性网格、令牌桶限流与实时枢纽

### 15.1 代际围栏三态熔断器（`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`）

朴素熔断器在 `HalfOpen` 下极易失控：两个探测并发穿过，或旧 `Closed` 代际里超时的请求迟到上报失败，直接把刚恢复的链路再次打断，甚至永久泄漏 `half_open_in_flight` 槽位。

`kboot_mesh::CircuitBreaker`（`kboot_mesh.k:219`）为每次放行颁发 `(admitted_state, admitted_epoch)` 令牌：
- `kboot_mesh::cb_allow`（`kboot_mesh.k:284`）在 `HalfOpen` 下经原子 CAS 仅放行 1 个探针；
- `kboot_mesh::cb_record_success_token`（`kboot_mesh.k:320`）与 `kboot_mesh::cb_record_failure_token`（`kboot_mesh.k:368`）严格比对 `admitted_epoch == cb.epoch`，过期代际的迟到回调一律忽略；
- 配合 `tasks::timeout` 中的 `using` 守卫（`AsyncFanoutTimeout.tla`），超时取消必释放探针槽位并记失败，彻底杜绝熔断器永久卡死在 `HalfOpen`。

### 15.2 取消安全舱壁隔离（`AsyncBulkheadIsolation.tla`）

单个慢下游会拖垮整台实例的线程与套接字。`kboot_mesh::Bulkhead`（`kboot_mesh.k:2042`）按依赖隔离并发度：
- `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms)`（`kboot_mesh.k:2165`）非阻塞排队并严守 `0 <= in_flight <= max_concurrent`；
- 请求超时或被上游取消时，`BulkheadPermit.dispose()` 立刻归还许可并唤醒下一等待者（`NoPermitLeakOnCancel`、`NeverExceedsMaxConcurrent`）。

### 15.3 毫令牌 `TokenBucket` 与 Full-Jitter `RetryPolicy`（`TokenBucketLimiter.tla`）

- **零浮点原子令牌桶（`kboot_mesh::TokenBucket`，`kboot_mesh.k:2330`）**：在原子槽内以整数**毫令牌**（`capacity * 1000`）计账，零浮点舍入漂移。`kboot_mesh::token_bucket_try_take`（`kboot_mesh.k:2379`）与 `await kboot_mesh::token_bucket_acquire_async`（`kboot_mesh.k:2402`）按单调时钟惰性补充并严限 `[0, capacity * 1000]`（`TokensWithinBounds`、`ConservationLaw`）。
- **AWS Full-Jitter 退避（`kboot_mesh::RetryPolicy`，`kboot_mesh.k:2442`）**：固定指数退避（`100ms, 200ms, 400ms`）会让数千客户端在故障恢复瞬间同步惊群。`kboot_mesh::retry_delay_jitter_ms(policy, attempt_idx, seed)`（`kboot_mesh.k:2449`）在 `[0, min(max_delay_ms, base_delay_ms * 2^attempt)]` 区间均匀随机采样，平滑打散重试洪峰。

### 15.4 跨进程 `Idempotency-Key` 与原子流消费偏移

- **`IdempotencyInbox.tla`**：支付与 Webhook 接口将客户端 `Idempotency-Key` 连同请求体 SHA-256 传给 `kboot_mesh::idempotency_begin_fenced`（`kboot_mesh.k:559`）：同键同体直接重放缓存响应，同键**异体**立即报 `409 Conflict`；落盘响应调用 `kboot_mesh::idempotency_complete_fenced`（`kboot_mesh.k:578`）并校验 `lease_epoch`，防止超时旧请求覆盖新结果。
- **精准一次 KMQ 流偏移（`StreamConsumerOffset.tla`）**：`kboot_mesh::kmq_http_produce_async`（`kboot_mesh.k:1623`）与 `kboot_mesh::kmq_http_poll_async`（`kboot_mesh.k:1649`）配合 `kboot_mesh::stream_consume_atomic`（`kboot_mesh.k:876`），在**同一 SQL 事务**内完成业务处理与 `_kboot_stream_offsets` 推进，崩溃恢复既不丢消息也不重放副作用。

### 15.5 `WsHub` 代际围栏防 FD 复用误杀（`WsHubLifecycle.tla`）

POSIX 内核会极速复用刚关闭的 `fd`：客户端 A 的 `fd = 17` 断开几毫秒后，内核就可能把 `fd = 17` 分配给新连入的客户端 B。若后台广播或租户踢人任务只按 `sock == 17` 强关，就会**误杀无辜的客户端 B**。

`kboot_realtime::WsHub` 为每次订阅分配全局单调的 `conn_gen`（`kboot_realtime::ws_hub_subscribe_gen`，`kboot_realtime.k:1045`），`kboot_realtime::ws_hub_close_client_fenced(hub, sock, conn_gen)`（`kboot_realtime.k:1091`）与 `kboot_realtime::ws_hub_revoke_tenant_actor`（`kboot_realtime.k:1267`）必须在锁内同时匹配 `(sock, conn_gen)` 才执行关闭，从数学上杜绝跨客户端 FD 误杀（`NoCrossClientFdClose`、`NoBroadcastToClosedSocket`）。

---

下一卷：**[第五卷 · 形式化验证反例取证与生产级工程化 →](part5-formal-verification-production.md)**
