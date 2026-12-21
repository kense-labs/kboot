# 第 19 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 5 组反例逐帧取证

单元测试只抽样开发者已经想到的执行路径，模型检验则穷举线程、定时器、崩溃与网络延迟的一切对抗性交错。本章介绍 KBoot 的五道 Fail-Closed TLC 2.19 校验门禁、全部 **34 套 TLA+ 规约全景矩阵**，以及 5 组附带真实不变量公式的反例逐帧取证。

---

## 19.1 五道 Fail-Closed 验证门禁（`make verify` & `make verify-large`）

1. **源码行号锚点（`anchors.sh`）**：每个变量与动作均绑定精确源码位置（`\* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6`），代码漂移立即阻断 CI；
2. **不变量摘要冻结（`.frozen`）**：每份规约附带 `.frozen` SHA-256 锁，杜绝暗中削弱 `INVARIANT`；
3. **强制开启死锁检测**：所有 `.cfg` 与 `.large.cfg` 严禁 `-deadlock`；
4. **队列清空 + 100% 动作覆盖**：PASS 必须满足非零状态数、待探索队列为空且每条 TLA+ 动作至少触发一次；
5. **植入变异体杀伤**：对每条不变量注入缺陷变异体，证明 TLC 确实能打出反例。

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

## 19.3 五组真实反例逐帧取证

### 1. 僵尸 Worker 迟到 ACK 令批次计数翻倍（`specs/tla/JobQueueLease.tla:120-124`）
```tla
BatchCountAtMostOne  == batchDone <= 1
BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
```
- **缺陷轨迹**：`State 1` Worker 1 领取（`leaseEpoch=1, batchDone=0`）→ `State 2` 租约过期 Worker 2 接管（`leaseEpoch=2`）→ `State 3` Worker 2 完成（`batchDone=1`）→ `State 4` Worker 1 苏醒执行无条件 `UPDATE` 将 `batchDone` 推到 `2`，击穿 `BatchCountAtMostOne`。
- **根治**（`kboot_queue.k:1069`）：`WHERE id = ? AND status = 'running' AND lease_epoch = ?` + 校验 `sqlite_changes == 1`。

### 2. 超时取消令熔断器永久卡死在 `HalfOpen`（`specs/tla/AsyncFanoutTimeout.tla:215-227`）
```tla
HalfOpenProbeBounded     == halfOpenInFlight <= MaxHalfOpenProbes
HalfOpenProbeNeverLeaked == (cbState = "HalfOpen" /\ activeProbes = 0) => (halfOpenInFlight = 0)
OpenSocketsZeroWhenIdle  == (activeChildren = 0) => (openSockets = 0)
```
- **缺陷轨迹**：`State 1` 进 `HalfOpen`（`halfOpenInFlight=1`）→ `State 2` `tasks::timeout` 在 `await net::read_async` 处取消探针 → `State 3` 写在 `await` 之后的失败记账永不运行，`halfOpenInFlight` 永久卡在 `1`，击穿 `HalfOpenProbeNeverLeaked`。
- **根治**：携带 `(admitted_state, admitted_epoch)` 的 `using` 守卫在取消展开时必然关套接字并调 `cb_record_failure_token`。

### 3. 陈旧 CDN 快照复活已吊销 JWKS 公钥（`specs/tla/JwksKeyRotation.tla:78-87`）
```tla
NoRevokedKeyResurrection    == (active \intersect revoked) = {}
NoStaleOrAlgConfusionAccept == badAccept = FALSE
```
- **缺陷轨迹**：吊销 `k1` 后定时刷新命中延迟 CDN 边缘旧 JSON 并整表覆盖 `active`，令已吊销 `k1` 原地复活，击穿 `NoRevokedKeyResurrection`。
- **根治**（`kboot_auth.k:1569`）：`JwksKeyRing` 保留粘性 `revoked = true` 墓碑，后续刷新一律过滤。

### 4. 回滚失败的取消事务毒化 `PgAsyncPool`（`specs/tla/PgAsyncTxGuard.tla:173-182`）
```tla
NoDoubleFinalize         == ~(commits > 0 /\ rollbacks > 0) /\ commits <= 1 /\ rollbacks <= 1
CleanConnectionOnRelease == (leaseState = "idle") => (~txActive /\ ~dirtySocket)
EvictOnDirtyRollback     == dirtySocket => (leaseState # "idle")
```
- **缺陷轨迹**：请求 A 取消后 `dispose(tx)` 同步 `ROLLBACK` 失败（`dirtySocket=TRUE`），若连接池忽略该标志直接还回 `"idle"`，下一个请求 B 将继承未决事务，击穿 `CleanConnectionOnRelease` 与 `EvictOnDirtyRollback`。
- **根治**（`kboot_orm.k:7126-7142`）：`pg_async_lease_apply_tx` 置位 `lease.broken = true`，归还时直接关闭并驱逐该套接字。

### 5. 循环 `@Injectable` 依赖栈溢出（`specs/tla/DiGraphResolution.tla:114-123`）
```tla
NoCycleAccepted         == \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])
OverrideTakesPrecedence == (resolvedViaProd \intersect OverrideKeys) = {}
StackCleanOnDone        == (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)
```
- **根治**（`kboot_config.k:1697-1786`）：`DiSession` 192B Slab 维护 16 槽 63 位 FNV-1a 哈希 `active_stack[16]`，遇环立即 `DI_ERR_CYCLE`，退出经 `defer di_pop_key(di)` 必归零（`StackCleanOnDone`）。

---

下一章：**[第 20 章 · 五进程竞态风暴、L1 可观测性（`203M ops/s`）与生产排障手册 →](ch20-race-storms-observability-runbook.md)**
