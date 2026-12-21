# TLA+ 形式化验证与 5 进程竞态压测

并发缺陷——更新丢失、僵尸锁持有者、Webhook 重复投递与工作流信号丢失——几乎无法靠常规单进程单元测试暴露。KBoot 通过双层防线给出确定性证明：**TLA+ / TLC 2.19 穷举模型检验** 与 **真实 5 进程并发竞态风暴压测**。

![9 套 TLA+ 形式化验证矩阵](../diagrams/svg/zh/tla-verification-matrix.svg)

## 1. TLA+ / TLC 2.19 形式化检验（`specs/tla/` — 34 套规约）

`specs/tla/` 下每份规约均通过 `anchors.sh` 与核心 K 源码精确行号绑定，经 TLC 2.19 穷举状态空间探索（开启死锁检测与 100% 动作覆盖率，Fail-Closed `VERDICT: PASS`），并通过注入缺陷突变体证明每条安全不变量都能稳定检出真实 Bug。

| 规约文件 | 所属子包 | 验证协议 | 核心安全不变量 |
|---|---|---|---|
| [`JobQueueLease.tla`](../../specs/tla/JobQueueLease.tla) | `kboot-queue` | 任务租约认领与崩溃恢复 | 单调 `lease_epoch` 围栏、过期 Worker ACK/Fail 严格 `409` 拒绝、批次计数精确一致 |
| [`JobChainHandoff.tla`](../../specs/tla/JobChainHandoff.tla) | `kboot-queue` | 幂等入队与父子任务链交接 | `enqueue_unique` 严格去重、父任务成功后才将子任务从 `waiting_chain` 转为 `pending` |
| [`WorkflowSignal.tla`](../../specs/tla/WorkflowSignal.tla) | `kboot-workflow` | 持久化工作流信号与 Saga | `BEGIN IMMEDIATE` 原子等待/投递（零丢失唤醒）、单次消费、Saga 补偿保护、终态不可变 |
| [`OutboxRelay.tla`](../../specs/tla/OutboxRelay.tla) | `kboot-orm` | 事务外箱中继 | UoW 提交/回滚原子性、多中继租约围栏、零幻影与零重复发布 |
| [`OptimisticLock.tla`](../../specs/tla/OptimisticLock.tla) | `kboot-orm` | 聚合根 CAS 乐观锁 | `WHERE id = ? AND version = loaded_version` 严格保证零更新丢失 |
| [`DistributedLock.tla`](../../specs/tla/DistributedLock.tla) | `kboot-orm` | 租约围栏分布式互斥锁 | 严格互斥、跨释放/重获取单调递增围栏纪元、僵尸持有者续约/释放彻底拦截 |
| [`CircuitBreaker.tla`](../../specs/tla/CircuitBreaker.tla) | `kboot-mesh` | 微服务熔断器 | `HalfOpen` 并发探针严格有界、`Open` 冷却期零放行、探针失败立刻重开、`Closed` 计数归零 |
| [`IdempotencyInbox.tla`](../../specs/tla/IdempotencyInbox.tla) | `kboot-mesh` | 跨进程幂等键与 Webhook 收件箱 | 跨 OS 进程至多一次副作用、载荷哈希冲突返回 `422`、确定性缓存重放、零幻影完成 |
| [`WsHubLifecycle.tla`](../../specs/tla/WsHubLifecycle.tla) | `kboot-realtime` | WebSocket 房间 Hub 生命周期 | `conn_gen` 连接代际围栏与无竞态断开清理 |
| [`TenantPoolIsolation.tla`](../../specs/tla/TenantPoolIsolation.tla) | `kboot-orm` | 多租户连接池 RLS 隔离与释放围栏 | 零跨租户会话泄漏、零双检出、重置失败连接必驱逐、过期 `lease_gen` 释放严格拒绝 |
| [`StreamConsumerOffset.tla`](../../specs/tla/StreamConsumerOffset.tla) | `kboot-mesh` | KMQ 流式消费者原子位点账本 | 副作用至多一次、位点绝不超前未提交效果、同 `event_id` 载荷冲突立即停机熔断 |
| [`WorkflowBudgetCancel.tla`](../../specs/tla/WorkflowBudgetCancel.tla) | `kboot-workflow` | AI/Agent 工作流预算围栏与协同取消 | 累计扣减永不超上限、崩溃重放不双扣、取消或策略撤权后零新增扣费 |
| [`TlsCertRotation.tla`](../../specs/tla/TlsCertRotation.tla) | `kboot-http` | 纯 K TLS 1.3 双缓冲证书热轮换 | 活动槽位永远有效、读者快照永不撕裂、校验失败轮换不污染活动槽位、代际单调递增 |
| [`LayeredCacheInvalidation.tla`](../../specs/tla/LayeredCacheInvalidation.tla) | `kboot-realtime` | L1+L2 多级缓存与纪元失效 | 失效后绝不命中陈旧/撤权条目、L1 纪元永不超前全局纪元、撤权键在 L2 必缺席 |
| [`NestedTxSavepoint.tla`](../../specs/tla/NestedTxSavepoint.tla) | `kboot-orm` | 嵌套 Savepoint 事务传播与只回滚标记 | 外层回滚彻底丢弃内层已释放写入、`rollbackOnly` 彻底阻断提交、事务深度状态严格一致 |
| [`MigrationLedger.tla`](../../specs/tla/MigrationLedger.tla) | `kboot-orm` | SHA-256 防漂移版本化迁移账本 | 迁移记录与 Schema 严格等价、已执行版本必有校验和、失败回滚零残留、永不重复执行 |
| [`UpgradeRollback.tla`](../../specs/tla/UpgradeRollback.tla) | `kboot-orm` | 迁移租约锁与 Expand/Verify/Contract 升级回退 | 单锁持有者互斥、锁纪元有界单调、滚动升级期读者双向兼容、未验证禁止 Contract、安全回退零数据丢失 |
| [`ServiceCredentialRotation.tla`](../../specs/tla/ServiceCredentialRotation.tla) | `kboot-auth` | KVault `OPS-01` 零重启双钥凭据轮换 | 活动密钥恒有效、过渡期满旧钥立刻拒收、历史密钥永不复用、活跃过渡期禁止截断、版本号单调递增 |
| [`QuotaReservation.tla`](../../specs/tla/QuotaReservation.tla) | `kboot-orm` | `INF-02` 两阶段额度预留、结算与释放 | `used + reserved <= Limit` 零超发、`reserved` 精确等于活跃预留和、余额非负、每笔预留至多终态结算/释放一次 |
| [`AsyncTaskCancelDispose.tla`](../../specs/tla/AsyncTaskCancelDispose.tla) | `kboot-http` | 异步任务 `await` 取消与嵌套 `using` / `dispose()` 栈展开 | 终态零资源泄漏、幂等 `dispose()` 至多释放一次、取消必回滚未提交内层事务、严格 LIFO（先内事务后外 Socket）释放序 |
| [`AsyncFanoutTimeout.tla`](../../specs/tla/AsyncFanoutTimeout.tla) | `kboot-mesh` | 异步扇出（`tasks::join2`/`tasks::timeout`）与取消安全熔断器 | `HalfOpen` 探针严格受限于 `MaxProbes`、超时取消后 `halfOpenInFlight` 必归零（零探针泄漏）、空闲/取消子任务 Socket 必关闭、所有取消分支确定性执行 `defer` 结算 |
| [`AsyncJobLeaseCancel.tla`](../../specs/tla/AsyncJobLeaseCancel.tla) | `kboot-queue` | `@Job` 异步任务租约与 `JobLeaseGuard` 取消释放 | 租约围栏确保至多完成一次、中途取消必经 `dispose()` 立即释放而非滞留 `running`、空闲/终态 Worker 绝不持有活跃守卫、幂等 `dispose()` 至多执行一次 |
| [`AsyncServerShutdownDrain.tla`](../../specs/tla/AsyncServerShutdownDrain.tla) | `kboot-http` | `AsyncServerHandle` 异步服务器优雅停机排空与 `AsyncPeerLease` | 进入 `draining` 后绝不再接新连接、监听 Socket 仅在 `activeConns == 0` 后关闭、`activeConns` 与活跃连接守卫严格相等、CAS 幂等释放至多一次 |
| [`JwksKeyRotation.tla`](../../specs/tla/JwksKeyRotation.tla) | `kboot-auth` | 多算法（`ES256` + `EdDSA`）OIDC JWKS 轮换、粘性吊销与 TTL 新鲜度 | 已吊销 `kid` 墓碑永不被陈旧快照复活、绝不放行过期缓存或算法混淆 Token、缓存刷新时间戳单调不回退 |
| [`PgAsyncPool.tla`](../../specs/tla/PgAsyncPool.tla) | `kboot-orm` | 取消安全、代际围栏异步 PostgreSQL 连接池（`PgAsyncPool`） | 并发零双检出、严格有界容量、握手取消/失败由 `defer` 必回收槽位、过期 `lease_gen` 释放严格拒绝、关闭后零空闲连接残留 |
| [`AsyncBulkheadIsolation.tla`](../../specs/tla/AsyncBulkheadIsolation.tla) | `kboot-mesh` | 取消安全异步舱壁限流器（`Bulkhead` / `BulkheadPermit`） | `inFlight <= MaxConcurrent` 严格上限、等待中途取消/超时下许可与等待者精确守恒、底层内存仅在关闭且零在途/零等待时幂等释放一次 |
| [`AsyncKeepAliveDrain.tla`](../../specs/tla/AsyncKeepAliveDrain.tla) | `kboot-http` | 异步优先 HTTP/1.1 Keep-Alive 连接复用与优雅停机排空 | `activeConns` 精确守恒、进入 `draining` 后绝不再发 `Connection: keep-alive`、单连接复用请求数严格有界、停机排空必收敛至零活跃连接 |
| [`PgTlsHandshake.tla`](../../specs/tla/PgTlsHandshake.tla) | `kboot-orm` | PostgreSQL `SSLRequest` + 纯 K RFC 8446 TLS 1.3 加密握手 | `PG_SSL_REQUIRE` 模式下严格零明文降级、仅在服务端回复 `'S'` 且握手成功后激活 TLS、失败/取消零 Socket 泄漏、握手失败前绝不发送认证凭据 |
| [`GracefulLifecycle.tla`](../../specs/tla/GracefulLifecycle.tla) | `kboot-config` / `kboot` | 声明式 `@OnStart` / `@OnShutdown` 应用生命周期与监听排空顺序 | 监听端口仅在 `@OnStart` 全部成功后打开（`ListenRequiresStartupOk`），`@OnShutdown` 仅在 `activeConns == 0` 排空后执行（`ShutdownHooksAfterDrain`），停机阶段绝不接新连接 |
| [`PgAsyncTxGuard.tla`](../../specs/tla/PgAsyncTxGuard.tla) | `kboot-orm` | 取消安全异步 PostgreSQL 事务守卫（`PgAsyncTxGuard`）与脏连接驱逐 | 事务至多提交或回滚一次（`NoDoubleFinalize`）、回滚/取消后绝不提交、归还连接池的空闲连接绝不携带未决事务或脏 Socket（`CleanConnectionOnRelease`、`EvictOnDirtyRollback`） |
| [`TotpReplayGuard.tla`](../../specs/tla/TotpReplayGuard.tla) | `kboot-auth` | RFC 6238 TOTP 多因素认证时间步重放围栏与一次性恢复码 | 同时间窗及偏移窗口内绝不接受重放码（`NoCodeReplay`）、`lastUsedStep` 严格单调递增（`MonotonicLastStep`）、每枚恢复码至多核销一次（`RecoveryCodeSingleUse`） |
| [`TokenBucketLimiter.tla`](../../specs/tla/TokenBucketLimiter.tla) | `kboot-mesh` | 取消安全原子令牌桶限流器（`TokenBucket`） | 令牌数严格位于 `0..Capacity`（`TokensBounded`）、时钟单调防倒退（`MonotonicClock`）、令牌严格守恒 `totalConsumed + tokens == Capacity + totalRefilled`（`StrictConservation`） |
| [`AsyncWorkerPoolDrain.tla`](../../specs/tla/AsyncWorkerPoolDrain.tla) | `kboot-queue` | 有界并发 `@Job` Worker 池（`run_worker_pool` / `run_worker_pool_async`）与优雅排空 | 并发上限 `inFlight <= MaxWorkers`（`BoundedConcurrency`）、停机信号后零新认领（`NoClaimAfterStop`）、仅在 `inFlight == 0` 后退出（`DrainBeforeExit`）、完成计数精确守恒 |
| [`DiGraphResolution.tla`](../../specs/tla/DiGraphResolution.tla) | `kboot-config` | 编译期 `@Injectable` / `@Inject` / `@Provide` / `@Override` 依赖图解析 | 严格拦截循环依赖（`NoCycleAccepted`）、DFS 活动栈有界（`StackBounded`）、`@Override` 测试替身严格优先于生产 Provider（`OverrideTakesPrecedence`）、终态栈必归零（`StackCleanOnDone`） |

一键运行全部 34 套规约（标准配置、大规模状态空间配置，或通过 KAct 本地完整 CI `make ci-kact`）：

```bash
make verify
make verify-large
```

## 2. 真实 5 进程 `./kpm` 并发竞态压测（`tests/kpm_cluster/`）

![5 进程微服务网格](../diagrams/svg/zh/mesh-kpm-cluster.svg)

`make test-kpm-race` 实时编译 [`ledger_svc.k`](../../tests/kpm_cluster/ledger_svc.k) 与 [`gateway_svc.k`](../../tests/kpm_cluster/gateway_svc.k)，由 `kpm` 拉起 **5 进程真实集群（`3 × ledger-svc` + `2 × gateway-svc`）** 并连续轰炸 6 场并发风暴：

1. **CAS 乐观锁扣款风暴**：60 并发扣款跨 3 个账本 OS 进程 → 余额精确一致，`0` 更新丢失。
2. **跨进程 Idempotency-Key 风暴**：30 并发 + 重放请求跨 2 网关 → 3 账本 → 精确扣款 `1` 次、缓存响应完全一致、载荷篡改严格 `422`。
3. **租约围栏分布式锁风暴**：跨 3 进程并发进入临界区 → 围栏纪元严格单调 `1..N`，`0` 区间重叠。
4. **多进程任务队列争抢**：80 次重复入队 → 40 创建 / 40 去重，3 竞争 Worker 消费 → 40/40 精确一次执行。
5. **签名 Outbox 中继与 Webhook 收件箱风暴**：HMAC 篡改 `401` 拒绝、30× 重复签名投递仅受理 `1` 次、双中继竞争精确 1-to-1 投递。
6. **实时杀进程故障转移与熔断恢复**：`kpm stop ledger-0` 后 10/10 故障转移；全部停止触发 `503 circuit_open`；重启后经 `HalfOpen`（单探针）→ `Closed` 自动自愈。

```bash
# 请顺序执行（二者共用本地 19100..19290 测试端口）：
make test-kpm-race && make test-dev-server
```
