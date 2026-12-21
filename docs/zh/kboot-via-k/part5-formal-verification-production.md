# 第五卷 · 形式化验证反例取证与生产级工程化

前四卷分别剖析了 KBoot 的运行时内存、网络协议、双引擎存储与分布式协作原语。本卷回答最后一个工程终极问题：**随着团队持续迭代代码，如何确保这些并发状态机永不退化？** 我们将逐层拆解五道 Fail-Closed TLC 2.19 校验关卡、5 组带真实 TLA+ 不变量与逐帧状态轨迹的反例取证、五进程竞态/模糊/长稳压测体系、零堆分配 W3C/OTLP 可观测性、确定性特性开关以及生产应急排障手册。

---

## 第 16 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 34 规约全景矩阵

### 16.1 根治“规约腐烂”的五道 Fail-Closed 门禁

如果 TLA+ 规约只写在设计评审文档里，六周后代码改动就会让规约与现实彻底脱节。KBoot 的 `make verify` 与 `make verify-large` 强制执行五道门禁，任一环节失败即阻断合并：

1. **源码行号锚点校核（`anchors.sh`）**：`specs/tla/*.tla` 中每个变量与动作均绑定精确源码位置：
   ```tla
   \* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6
   \* anchor Put: kboot_realtime.k:1314-1325@ab5ffc6
   ```
   启动 TLC 前先逐行核对真实 K 源码与符号，代码重构若未同步验证规约即刻报错。
2. **不变量摘要冻结（`.frozen`）**：每份规约附带 `specs/tla/<Spec>.frozen` SHA-256 摘要，防止有人通过悄悄削弱或删除 `INVARIANT` 让红灯变绿。
3. **强制开启死锁检测**：所有 `.cfg` 与 `.large.cfg` 均禁用 `-deadlock`，任何靠永久卡死换取“不损坏数据”的缺陷协议都会被当场抓出。
4. **队列清空 + 100% 动作覆盖**：PASS 必须满足非零状态空间、待探索队列为空、且**每一条 TLA+ 动作至少触发一次**，防止手误屏蔽超时或崩溃分支。
5. **植入变异体杀伤**：为每条核心不变量构造故意删掉围栏的缺陷变异体（如去掉 `AND lease_epoch = ?` 或跳过 `dirty_socket` 驱逐），证明 TLC 确实能打出反例。

### 16.2 34 份 TLA+ 规约全景验证矩阵

| 子系统 | TLA+ 规约（共 34 份） | 核心已证安全性质 |
| :--- | :--- | :--- |
| **运行时、异步与 DI（6）** | `AsyncTaskCancelDispose`, `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `GracefulLifecycle`, `DiGraphResolution`, `AsyncWorkerPoolDrain` | 取消时严格 LIFO `using` 析构、保活/停机零丢请求、`@OnShutdown` 逆序执行、DI 无环 + `@Override` 优先 + 退出清栈、Worker 池排空后在途为零 |
| **安全与密码学（4）** | `JwksKeyRotation`, `TlsCertRotation`, `ServiceCredentialRotation`, `TotpReplayGuard` | 吊销 `kid` 粘性墓碑与零算法混淆、双缓冲 TLS 无撕裂切换、双密钥零停机重叠、TOTP 单调时间步与一次性恢复码 |
| **持久化与多租户（9）** | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation` | 事务回滚下零丢失更新、零幽灵外箱、LIFO 嵌套保存点、校验和漂移拒启、`PG_SSL_REQUIRE` 零明文、脏取消事务套接字驱逐、多租户 RLS 零越权 |
| **锁、配额与缓存（3）** | `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` | 代际围栏互斥、配额上限守恒、O(1) 代际失效零 L1 脏读 |
| **队列与工作流（5）** | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `WorkflowSignal`, `WorkflowBudgetCancel` | `lease_epoch` 拒杀僵尸 Worker、父子任务原子交接、取消秒级还租、零丢唤醒信号、AI/Agent 预算硬上限 |
| **微服务网格与实时（7）** | `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` | 双代际单半开探针 + 取消归还、取消零许可泄漏、毫令牌守恒、围栏幂等重放、原子流偏移、`conn_gen` 防 FD 复用误杀 |

---

## 第 17 章 · 反例取证：上线前被 TLC 抓获的 5 个真实生产级 Bug

阅读逐帧状态轨迹是建立并发直觉最快的方式。以下 5 组取证均直接对应 `specs/tla/*.tla` 中的真实不变量与生产代码行。

### 取证 #1 · 僵尸 Worker 迟到 ACK 导致批次计数翻倍（`JobQueueLease.tla`）

- **真实不变量**（`specs/tla/JobQueueLease.tla:120-124`）：
  ```tla
  BatchCountAtMostOne  == batchDone <= 1
  BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
  ```
- **缺陷交错轨迹（缺少 `AND lease_epoch = ?`）**：
  - `State 1`：Worker 1 领取任务（`leaseEpoch = 1, batchDone = 0`）；
  - `State 2`（`LeaseExpire`）：租约到期重置回 `'pending'`，Worker 2 重新领取（`leaseEpoch = 2`）；
  - `State 3`：Worker 2 正常执行完毕并更新完成计数（`batchDone = 1`）；
  - `State 4`：Worker 1 从慢速调用中恢复并执行无条件 `UPDATE`，将 `batchDone` 再次加一变成 `2`！
  - **触发违背**：`BatchCountAtMostOne` 被击穿，批次完成回调被重复触发两次。
- **KBoot 根治**（`kboot_queue.k:1069`）：`job_lease_complete` 与 `job_lease_fail` 强制附带 `WHERE id = ? AND status = 'running' AND lease_epoch = ?` 并检查 `sqlite_changes == 1`，State 4 命中 0 行直接失效。

### 取证 #2 · 超时取消令熔断器永久卡死在 `HalfOpen`（`AsyncFanoutTimeout.tla`）

- **真实不变量**（`specs/tla/AsyncFanoutTimeout.tla:215-227`）：
  ```tla
  HalfOpenProbeBounded     == halfOpenInFlight <= MaxHalfOpenProbes
  HalfOpenProbeNeverLeaked == (cbState = "HalfOpen" /\ activeProbes = 0) => (halfOpenInFlight = 0)
  OpenSocketsZeroWhenIdle  == (activeChildren = 0) => (openSockets = 0)
  ```
- **缺陷交错轨迹（失败记账写在 `await` 之后）**：
  - `State 1`：熔断器从 `Open -> HalfOpen`，`cb_allow_token` 置 `halfOpenInFlight = 1` 放行探针 A；
  - `State 2`（`FireTimeout`）：外层 `tasks::timeout` 在 `await net::read_async` 挂起点取消探针 A；
  - `State 3`：`await` 之后的 `cb_record_failure_token` 永远没有运行机会，`activeProbes` 归 `0` 但 `halfOpenInFlight` 永久卡在 `1`；
  - **触发违背**：`HalfOpenProbeNeverLeaked` — 即使下游恢复正常，所有后续请求也会因为半开名额已满被永久拒绝。
- **KBoot 根治**：由携带 `(admitted_state, admitted_epoch)` 的 `using` 守卫托管探针，取消展开时 `dispose()` 必释放套接字并调用 `kboot_mesh::cb_record_failure_token`。

### 取证 #3 · 陈旧 CDN 边缘缓存复活已吊销 JWKS 公钥（`JwksKeyRotation.tla`）

- **真实不变量**（`specs/tla/JwksKeyRotation.tla:78-87`）：
  ```tla
  NoRevokedKeyResurrection    == (active \intersect revoked) = {}
  NoStaleOrAlgConfusionAccept == badAccept = FALSE
  ```
- **缺陷交错轨迹（刷新时整表覆盖）**：
  - `State 1`：公钥 `k1` 在役（`active = {"k1"}, revoked = {}`）；
  - `State 2`：安全团队紧急吊销泄露的 `k1`（`active = {}, revoked = {"k1"}`）；
  - `State 3`：定时刷新任务命中延迟未刷新的 CDN 边缘节点，拉回含 `k1` 的旧 JSON 并整表覆盖内存密钥表；
  - **触发违背**：`NoRevokedKeyResurrection` — 已吊销的 `k1` 原地复活，攻击者伪造令牌重新通过验签。
- **KBoot 根治**（`kboot_auth.k:1569`）：`kboot_auth::JwksKeyRing` 为每个吊销 `kid` 保留粘性墓碑（`revoked = true`），`jwks_refresh_json` 刷新时自动过滤墓碑项并绑定精确 `alg`。

### 取证 #4 · 回滚失败的取消事务毒化异步 PG 连接池（`PgAsyncTxGuard.tla`）

- **真实不变量**（`specs/tla/PgAsyncTxGuard.tla:173-182`）：
  ```tla
  NoDoubleFinalize         == ~(commits > 0 /\ rollbacks > 0) /\ commits <= 1 /\ rollbacks <= 1
  CleanConnectionOnRelease == (leaseState = "idle") => (~txActive /\ ~dirtySocket)
  EvictOnDirtyRollback     == dirtySocket => (leaseState # "idle")
  ```
- **缺陷交错轨迹（忽略失败的 `ROLLBACK` 直接还池）**：
  - `State 1`（`AcquireLease` → `BeginTx`）：请求 A 借出 3 号槽位并发出 `BEGIN` + `INSERT`（`txActive = TRUE`）；
  - `State 2`（`DisposeRollbackDirty`）：请求 A 取消，`dispose(tx)` 同步发送 `ROLLBACK` 但遭遇网络卡顿返回 `< 0`，`dirtySocket = TRUE`；
  - `State 3`：朴素连接池未检查 `dirtySocket`，把 3 号槽放回 `leaseState = "idle"`；
  - **触发违背**：`CleanConnectionOnRelease` 与 `EvictOnDirtyRollback` — 下一个请求 B 借出该连接并继承未决事务状态！
- **KBoot 根治**（`kboot_orm.k:7126-7142`）：`PgAsyncTxGuard.dispose()` 在回滚失败时置 `tx.dirty_socket = true`，经 `kboot_orm::pg_async_lease_apply_tx(lease, tx)` 置位 `lease.broken = true`，驱动 `pg_async_lease_release` 关闭并驱逐该套接字（`ReleaseEvictDirty`）。

### 取证 #5 · 循环 `@Injectable` 依赖引发栈溢出（`DiGraphResolution.tla`）

- **真实不变量**（`specs/tla/DiGraphResolution.tla:114-123`）：
  ```tla
  NoCycleAccepted         == \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])
  OverrideTakesPrecedence == (resolvedViaProd \intersect OverrideKeys) = {}
  StackCleanOnDone        == (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)
  ```
- **缺陷交错轨迹（无活动栈递归解析）**：`A` 注入 `B`、`B` 注入 `A`，朴素递归无界深入直到栈溢出或返回半初始化结构。
- **KBoot 根治**（`kboot_config.k:1697-1786`）：`kboot_config::DiSession` 使用 192 字节原子 Slab（`24 × i64` 字）维护 16 槽 63 位 FNV-1a 哈希 `active_stack[16]`。`di_push_key` 在每次递归前扫描活动栈，命中即返回 `DI_ERR_CYCLE`（`2`）且深度封顶 `DI_MAX_DEPTH = 16`；退出路径经 `defer di_pop_key(di)` 保证无论正常完成还是报错中止，栈深度必归 `0`（`StackCleanOnDone`）。

---

## 第 18 章 · 五进程竞态压测、可观测性与生产排障手册

### 18.1 超越单元测试的真实系统验证体系

| 验证命令 | 覆盖范围与断言目标 |
| :--- | :--- |
| **`make test-kpm-race`** | 拉起 5 个独立 OS 进程同时猛击同一份 SQLite WAL，高并发争抢 `DistributedLock`、`JobQueueLease`、`IdempotencyInbox`、`QuotaReservation` 与 `OptimisticLock`，验证零未处理 `SQLITE_BUSY`、零重复领取、账目精确守恒 |
| **`make test-fuzz`** | 持续灌入畸形 HTTP/1.1 报文、冲突 `Transfer-Encoding`/`Content-Length` 走私包、超大 Gzip 炸弹、深度嵌套 JSON、分片 WebSocket 帧与篡改 JWT/TOTP，验证零 Panic、零泄漏 |
| **`make test-soak`** | 持续施加 Keep-Alive + Gzip + SSE 负载并并发触发 `SIGTERM` 优雅排空，验证在途请求零丢包且 RSS 平稳 |
| **`make ci-kact`** | 通过 `kact` 在本地完整跑通 `.github/workflows/ci.yml` 的全部 5 个 CI Job（纯 K 审计、命名与 DDD 巡检、13 子包 + 4 示例 + 模糊测试、34 套 TLA+ 规约、文档站 0 断链 / 0 过期 API 符号校验） |

### 18.2 零堆分配 W3C 链路追踪、OTLP 批报与 Prometheus 指标

```k
// W3C traceparent 透传 + RAII SpanGuard + Prometheus 计数
let tc = kboot_config::w3c_child_context(req.header("traceparent"));
var out_tp: u8[>..] = [];
kboot_config::w3c_format_traceparent(tc, out_tp);
let _ = resp.header("traceparent", out_tp[..]);

using var span = kboot_config::span_start("orders-api", "orders.create", tc);
let t0_ns = clock_ns();
let order, err = await kboot_ddd::dispatch_command<kboot_models::Order>(ctx, cmd);
let elapsed_us = (clock_ns() - t0_ns) / 1000;

kboot_config::metric_inc(metrics, "orders_create_total", 1);
if !err.is_ok() {
    kboot_config::span_mark_error(span, err.code[..]);
    kboot_config::metric_inc(metrics, "orders_create_errors_total", 1);
}
let _ = kboot_config::span_finish_into(span, otlp_batcher);
```

- `kboot_config::w3c_child_context`（`kboot_config.k:1334`）解析入站 `00-<32hex>-<16hex>-<flags>`，继承 `trace_id` 并以 OS CSPRNG 生成子 `span_id`；
- `kboot_config::OtlpBatcher`（`kboot_config.k:1037`）通过 `otlp_batch_render_json` 无堆抖动输出 OTLP JSON；
- `kboot_config::LatencyHistogram`（`kboot_config.k:697`）与 `kboot_config::metric_inc`（`kboot_config.k:630`）以 O(1) 原子桶计数驱动 `/metrics`。

### 18.3 确定性特性开关与应急急停（`FeatureFlagSet`）

```k
var flags = kboot_config::FeatureFlagSet { .. };
let _ = kboot_config::flag_load_from_config(flags, cfg, "FLAG_");
let _ = kboot_config::flag_set(flags, "checkout_v2", true, 10);   // 10% 确定性灰度

if kboot_config::flag_is_enabled(flags, "checkout_v2", user_id[..]) {
    // 走 v2 结账链路
}

// 线上告急一键急停：瞬时覆盖所有灰度比例与白名单
let _ = kboot_config::flag_kill(flags, "checkout_v2", true);
```

`kboot_config::flag_rollout_bucket(flag_key, subject_id)` 对 `(flag_key, subject_id)` 确定性映射到 `0..99`，同一用户在多实例、多次请求间永不闪烁。

### 18.4 生产诊断与应急排障手册

| 故障现象 / 发版巡检 | 命令或端点 | 排查与处置动作 |
| :--- | :--- | :--- |
| **架构分层与命名规范巡检** | `kboot audit` | 核验 `kboot_routes::*` 零 SQL/ORM 调用，以及 `@Command`/`@Query`/`@DomainEventMeta`/`@Table`/`@JsonName` 合规 |
| **工具链与锁文件体检** | `kboot doctor` | 核验 `klang >= 0.8.3`、原生 `sqlite3`/TLS 符号、`kpm` 与 `k.lock` 一致性 |
| **Kubernetes 探针分离** | `GET /healthz` vs `GET /readyz` | `/healthz` 仅判存活；收到 `SIGTERM` 或 `@HealthCheck` 失败时 `/readyz` 立刻翻 `503` 通知网关摘流，同时让在途请求自然排空 |
| **长尾延迟飙升 / 连接打满** | `GET /metrics` | 联合对照 `LatencyHistogram` p99、`PgAsyncPool`（`active`/`idle`/`timeouts`）、`Bulkhead`（`waiters`/`rejected`）与 `CircuitBreaker` 跃迁 |
| **启动报 `migration_checksum_drift`** | 启动日志 | 历史已执行迁移文件被修改；恢复原文件内容，并新增正向迁移按 `UpgradeRollback` 的扩→验→缩三阶段推进 |
| **后台任务频繁重试或僵尸接管** | 查 `_kboot_jobs.lease_epoch` | 处理器 p99 耗时超过 `lease_ms`；调大 `lease_ms` 或拆分单任务批大小 |
| **取消风暴下连接池枯竭** | 查 `PgAsyncPool` `stale_rej` / 驱逐数 | 确认事务退出前均调用 `pg_async_lease_apply_tx(lease, tx)`，并合理设置 PostgreSQL 侧 `idle_in_transaction_session_timeout` |

---

返回 **[《KBoot via K》序言与全书导览](index.md)** · 查看 **[34 份 TLA+ 形式化验证报告 →](../verification.md)**
