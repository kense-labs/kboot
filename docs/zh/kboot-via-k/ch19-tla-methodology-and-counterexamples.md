# 第 19 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 5 组反例逐帧取证

单元测试只抽样开发者已经想到的执行路径，显式状态模型检验则穷举线程、超时、崩溃与网络延迟的一切对抗交错。本章介绍 TLC 2.19 内存指纹 BFS 探索原理、KBoot 覆盖全部 **34 套 TLA+ 规约** 的五道 Fail-Closed 门禁，以及 5 组附带真实不变量、植入变异体与最短反例状态表的深度取证。

---

## 19.1 TLC 2.19 BFS 指纹探索与五道 Fail-Closed 门禁

TLC 从 `Init` 出发执行并行**广度优先搜索（BFS）**，将每个已访状态压缩为 64 位指纹存入内存 `FPSet`。因为 BFS 按步数由浅入深展开，TLC 发现的第一个反例天然就是从初始态直达违背态的**最短路径**。KBoot 对全部 34 套规约运行小/大双规模配置（`make verify` 的 `.cfg` 与 `make verify-large` 的 `.large.cfg`），强制过五关：

1. **源码行号锚点（`anchors.sh`）**：每个状态变量与动作绑定精确源码行（`\* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6`），源码漂移即刻阻断 CI；
2. **不变量摘要冻结（`.frozen`）**：`.frozen` SHA-256 锁死 `INVARIANT` 块，杜绝暗中削弱安全属性；
3. **强制开启死锁检测**：全部 `.cfg` 与 `.large.cfg` 严禁 `-deadlock`；
4. **队列清空 + 100% 动作覆盖**：PASS 要求非零状态数、待探索队列清空、且每条 TLA+ 动作至少触发一次；
5. **植入变异体杀伤**：对每条不变量刻意构造 1 行缺陷变异体，验证 TLC 确实能打出反例。

---

## 19.2 34 份 TLA+ 规约全景矩阵

| 子系统 | TLA+ 规约（共 34 份） | 核心已证安全性质 |
| :--- | :--- | :--- |
| **运行时、异步与 DI（6）** | `AsyncTaskCancelDispose`, `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `GracefulLifecycle`, `DiGraphResolution`, `AsyncWorkerPoolDrain` | LIFO 取消析构、保活/停机零丢请求、`@OnShutdown` 逆序、DI 无环 + `@Override` 优先、排空后在途为零 |
| **安全与密码学（4）** | `JwksKeyRotation`, `TlsCertRotation`, `ServiceCredentialRotation`, `TotpReplayGuard` | 吊销 `kid` 粘性墓碑、双缓冲 TLS 无撕裂切换、双密钥零停机重叠、TOTP 单调步长与一次性恢复码 |
| **持久化与多租户（9）** | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation` | 事务回滚零丢失更新、零幽灵外箱、LIFO 保存点、校验和漂移拒启、`PG_SSL_REQUIRE` 零明文、脏取消事务驱逐、多租户 RLS 隔离 |
| **锁、配额与缓存（3）** | `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` | 代际围栏互斥、配额上限守恒、O(1) 代际失效 |
| **队列与工作流（5）** | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `WorkflowSignal`, `WorkflowBudgetCancel` | `lease_epoch` 拒杀僵尸 Worker、父子交接、取消秒级还租、零丢唤醒信号、AI 预算硬上限 |
| **微服务网格与实时（7）** | `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` | 双代际半开探针 + 取消归还、零许可泄漏、毫令牌守恒、围栏幂等、原子流偏移、`conn_gen` 防 FD 复用误杀 |

---

## 19.3 五组真实反例逐帧取证（含植入变异体与最短反例表）

### 1. 僵尸 Worker 迟到 ACK 令批次计数翻倍（`specs/tla/JobQueueLease.tla:120-124`）
```tla
BatchCountAtMostOne  == batchDone <= 1
BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
```
- **植入变异体**：删掉 `job_lease_complete`（`kboot_queue.k:1069`）里的 `AND lease_epoch = ?`。
- **TLC 最短反例轨迹**：
  | 步数 | 触发动作 | `status` | `leaseEpoch` | `worker1` | `worker2` | `batchDone` |
  | :---: | :--- | :---: | :---: | :---: | :---: | :---: |
  | 1 | `Claim(w1)` | `running` | `1` | `ep=1` | `idle` | `0` |
  | 2 | `LeaseExpire` -> `Claim(w2)` | `running` | `2` | `ep=1`（停顿） | `ep=2` | `0` |
  | 3 | `Complete(w2)` | `completed` | `2` | `ep=1`（停顿） | `idle` | `1` |
  | 4 | `Complete(w1)` *（变异体）* | `completed` | `2` | `idle` | `idle` | **`2`（违背！）** |
- **生产护栏**：`WHERE id = ? AND status = 'running' AND lease_epoch = ?` + `sqlite_changes == 1`。

### 2. 超时取消令熔断器永久卡死在 `HalfOpen`（`specs/tla/AsyncFanoutTimeout.tla:215-227`）
```tla
HalfOpenProbeBounded     == halfOpenInFlight <= MaxHalfOpenProbes
HalfOpenProbeNeverLeaked == (cbState = "HalfOpen" /\ activeProbes = 0) => (halfOpenInFlight = 0)
OpenSocketsZeroWhenIdle  == (activeChildren = 0) => (openSockets = 0)
```
- **植入变异体**：把 `cb_record_failure_token` 写在 `await net::read_async` 之后而非 `dispose()` 内。
- **最短反例**：`Open -> HalfOpen`（`halfOpenInFlight=1`）→ `FireTimeout` 取消子协程 → `activeProbes=0` 而 `halfOpenInFlight` 永久停留在 `1`，击穿 `HalfOpenProbeNeverLeaked`。
- **生产护栏**：携带 `(admitted_state, admitted_epoch)` 的 `using` 守卫在取消展开时无条件释放套接字并调用 `cb_record_failure_token`。

### 3. 陈旧 CDN 快照复活已吊销 JWKS 公钥（`specs/tla/JwksKeyRotation.tla:78-87`）
```tla
NoRevokedKeyResurrection    == (active \intersect revoked) = {}
NoStaleOrAlgConfusionAccept == badAccept = FALSE
```
- **植入变异体**：刷新时整表覆盖 `active` 而不与粘性墓碑 `revoked` 过滤。
- **最短反例**：吊销 `k1` 后定时刷新命中延迟 CDN 边缘节点，重新写入 `active={"k1"}`，击穿 `NoRevokedKeyResurrection`。
- **生产护栏**（`kboot_auth.k:1569`）：`JwksKeyRing` 永久保留 `revoked = true` 墓碑。

### 4. 回滚失败的取消事务毒化 `PgAsyncPool`（`specs/tla/PgAsyncTxGuard.tla:173-182`）
```tla
NoDoubleFinalize         == ~(commits > 0 /\ rollbacks > 0) /\ commits <= 1 /\ rollbacks <= 1
CleanConnectionOnRelease == (leaseState = "idle") => (~txActive /\ ~dirtySocket)
EvictOnDirtyRollback     == dirtySocket => (leaseState # "idle")
```
- **植入变异体**：归还租约前省略 `pg_async_lease_apply_tx(lease, tx)`。
- **最短反例**：`AcquireLease` → `BeginTx` → `DisposeRollbackDirty`（`dirtySocket=TRUE`）→ `ReleaseCleanToPool`（`leaseState="idle"`），击穿 `CleanConnectionOnRelease` 与 `EvictOnDirtyRollback`。
- **生产护栏**（`kboot_orm.k:7126-7142`）：`pg_async_lease_apply_tx` 置 `lease.broken = true` 驱逐并关闭脏套接字。

### 5. 循环 `@Injectable` 依赖引发栈溢出（`specs/tla/DiGraphResolution.tla:114-123`）
```tla
NoCycleAccepted         == \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])
OverrideTakesPrecedence == (resolvedViaProd \intersect OverrideKeys) = {}
StackCleanOnDone        == (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)
```
- **植入变异体**：去掉 `di_push_key` 中的 `active_stack[0..depth]` 环扫描。
- **最短反例**：`PushKey("A")` → `PushKey("B")` → `PushKey("A")` 击穿 `NoCycleAccepted`。
- **生产护栏**（`kboot_config.k:1697-1786`）：`DiSession` 192B Slab（16 槽 63 位 FNV-1a 哈希 `active_stack[16]`）遇环立即返回 `DI_ERR_CYCLE`，退出经 `defer di_pop_key(di)` 必归零。

---

下一章：**[第 20 章 · 五进程竞态风暴、L1 可观测性（`203M ops/s`）与生产排障手册 →](ch20-race-storms-observability-runbook.md)**
