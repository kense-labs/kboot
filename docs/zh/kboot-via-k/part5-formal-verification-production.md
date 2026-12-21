# 第五卷 · 形式化验证反例取证与生产级工程化

> **第一性原理**：单元测试只抽样你已经想到的执行路径；模型检验穷举你从未想到过的对抗性并发交错。每一个并发原语在通过 Fail-Closed TLC 证明、植入变异体杀伤验证与真实多进程竞态风暴之前，都应默认有罪。

---

## 第 16 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 34 规约全景矩阵

### 16.1 为什么大多数形式化规约会腐烂——以及 KBoot 如何根治

写在 PPT 里的 TLA+ 规约六周后就会与代码脱节。KBoot 在 `Makefile`（`make verify` 与 `make verify-large`）中强制运行**五道 Fail-Closed 验证关卡**：

1. **源码锚点校验（`anchors.sh`）**：`specs/tla/*.tla` 中每个状态变量与动作都带有源码锚点（`\* anchor <Var>: <file>:<lines>@<commit>`）。启动 TLC 前先核对真实 K 源码行号与符号，任何静默漂移直接阻断 CI；
2. **不变量哈希冻结（`.frozen`）**：每份规约附带 `.frozen` SHA-256 锁，彻底杜绝通过悄悄删弱 `INVARIANT` 来“骗过”模型检验；
3. **强制死锁检测**：所有 `.cfg` 与 `.large.cfg` 一律开启死锁检测（严禁 `-deadlock`），靠永久卡死换取“不损坏数据”的协议会立刻报错；
4. **100% 动作覆盖率**：PASS 裁决要求状态数非零、探索队列清空、且**每一条 TLA+ 动作至少触发一次**，防止手误屏蔽对抗分支；
5. **植入变异体杀伤**：每条不变量均经刻意注入的缺陷变异体验证，证明它真能抓出对应的线上 Bug。

### 16.2 34 份 TLA+ 规约全景验证矩阵

| 子系统 | TLA+ 规约（共 34 份） | 核心已证安全不变量 |
| :--- | :--- | :--- |
| **运行时、异步与 DI（6）** | `AsyncTaskCancelDispose`, `AsyncKeepAliveDrain`, `AsyncServerShutdownDrain`, `GracefulLifecycle`, `DiGraphResolution`, `AsyncWorkerPoolDrain` | 取消时严格 LIFO `using` 析构、保活与优雅停机零丢请求、`@OnShutdown` 严格逆序、DI 无环与作用域隔离、停机排空后在途为零 |
| **安全与密码学（4）** | `JwksKeyRotation`, `TlsCertRotation`, `ServiceCredentialRotation`, `TotpReplayGuard` | 吊销 `kid` 粘性墓碑、双缓冲 TLS 证书无撕裂切换、双密钥零停机轮换、TOTP 单调时间步与一次性恢复码 |
| **持久化与多租户（9）** | `OptimisticLock`, `OutboxRelay`, `NestedTxSavepoint`, `MigrationLedger`, `UpgradeRollback`, `PgTlsHandshake`, `PgAsyncPool`, `PgAsyncTxGuard`, `TenantPoolIsolation` | 零丢失更新、零幽灵外箱、LIFO 嵌套保存点、校验和漂移拒启、`PG_SSL_REQUIRE` 零明文、脏取消事务驱逐、多租户 RLS 零跨租户泄漏 |
| **锁、配额与缓存（3）** | `DistributedLock`, `QuotaReservation`, `LayeredCacheInvalidation` | 代际围栏互斥、配额上限守恒、O(1) 代际失效零 L1 脏读 |
| **队列与工作流（5）** | `JobQueueLease`, `JobChainHandoff`, `AsyncJobLeaseCancel`, `WorkflowSignal`, `WorkflowBudgetCancel` | `lease_epoch` 拒杀僵尸 Worker、父子任务原子交接、取消秒级还租、零丢唤醒信号、AI/Agent 预算硬上限 |
| **微服务网格与实时（7）** | `CircuitBreaker`, `AsyncFanoutTimeout`, `AsyncBulkheadIsolation`, `TokenBucketLimiter`, `IdempotencyInbox`, `StreamConsumerOffset`, `WsHubLifecycle` | 半开单探针 + 代际围栏、取消零许可泄漏、毫令牌守恒、围栏幂等重放、原子流偏移、`conn_gen` 防 FD 复用误杀 |

---

## 第 17 章 · 反例取证：上线前被 TLC 抓获的 5 个真实生产级 Bug

内化分布式系统设计的捷径是逐帧解剖真实反例路径。以下 5 组交错时序会击穿大多数主流框架，而 KBoot 通过结构化守卫让它们在数学上不可达。

### 取证 #1 · 僵尸 Worker 迟到 ACK 覆盖已重领任务（`JobQueueLease.tla`）
- **故障交错**：`State 1` Worker 1 领走 `job_42` → `State 2` 租约过期，Worker 2 接管执行 → `State 3` Worker 1 从卡顿中苏醒，执行无条件的 `SET status = 'done' WHERE id = 42` → 队列误判任务完成或并发重跑，下游数据撕裂。
- **KBoot 根治**：每次领取原子递增 `lease_epoch`，`kboot_queue::job_lease_complete` 与 `job_lease_fail` 强制附带 `AND lease_epoch = ?`，迟到写入命中 0 行直接失效。

### 取证 #2 · 超时取消导致熔断器永久卡死在 `HalfOpen`（`AsyncFanoutTimeout.tla`）
- **故障交错**：`State 1` 熔断器从 `Open` 转 `HalfOpen` 并置 `half_open_in_flight = 1` 放行探针 A → `State 2` 外层 `tasks::timeout` 触发取消探针 A → `State 3` 写在 `await http_get(...)` 之后的 `cb_record_failure` 永远得不到执行 → `half_open_in_flight` 永久为 `1`，即使下游恢复服务也永不自愈。
- **KBoot 根治**：通过 `using` 守卫携带 `(admitted_state, admitted_epoch)`，取消展开时 `dispose()` 无条件释放探针槽位并调用 `kboot_mesh::cb_record_failure_token`。

### 取证 #3 · 陈旧 CDN 缓存复活已吊销 JWKS 公钥（`JwksKeyRotation.tla`）
- **故障交错**：`State 1` 安全团队紧急吊销泄露的 `kid = "k-2026-01"` → `State 2` 10 秒后定时任务拉取 JWKS 命中延迟未刷新的 CDN 边缘节点 → `State 3` 朴素实现整表覆盖内存密钥环，**已吊销密钥原地复活**，攻击者伪造的 JWT 再次畅通无阻。
- **KBoot 根治**：`kboot_auth::JwksKeyRing` 为吊销密钥写入永久粘性墓碑（`revoked = true`），`jwks_refresh_json` 导入前必检墓碑，确保已吊销 `kid` 永不复活。

### 取证 #4 · 取消的 `BEGIN` 事务毒化异步 PG 连接池（`PgAsyncTxGuard.tla`）
- **故障交错**：`State 1` 请求 A 借出 3 号 PG 套接字执行 `BEGIN` + `INSERT` → `State 2` 客户端断连触发 `task_scope()` 取消 → `State 3` 朴素连接池的同步 `dispose()` 无法 `await ROLLBACK`，直接把 3 号套接字归还空闲队列 → `State 4` 请求 B 借到 3 号套接字并 `COMMIT`，**把请求 A 已取消的脏数据提交到了请求 B 的上下文中**！
- **KBoot 根治**：`kboot_orm::PgAsyncTxGuard.dispose()` 一旦发现 `tx.active == true` 立刻标记 `tx.dirty = true`，由 `pg_async_lease_apply_tx` 强关并从 `PgAsyncPool` 驱逐该套接字，TCP `FIN` 驱动 PostgreSQL 自动回滚。

### 取证 #5 · 循环依赖 `@Injectable` 引发栈溢出（`DiGraphResolution.tla`）
- **故障交错**：`State 1` 服务 A `@Inject("B")`，服务 B `@Inject("A")` → `State 2` 朴素递归解析陷入无限循环直至栈溢出或返回半初始化结构。
- **KBoot 根治**：`kboot_config::DiSession` 在 DFS 解析期间维护显式 `active_stack` 位掩码（`DiGraphResolution.tla`：`AcyclicResolution`、`ScopedNeverCapturedBySingleton`），遇回边瞬间 Fail-Closed 报环路诊断，同时禁止 `@Singleton` 捕获 `@Scoped` 服务（杜绝 Captive Dependency 内存泄漏）。

---

## 第 18 章 · 五进程竞态压测、可观测性与生产排障手册

### 18.1 超越单元测试：多进程竞态、模糊测试与长稳排空

形式化验证证明协议无漏洞，真实压测验证编译产物与操作系统内核交互无漏洞：
- **五进程 `kpm` 竞态风暴（`make test-kpm-race`）**：同时拉起 5 个独立 KBoot 进程猛击同一份 SQLite WAL 数据库，高并发争抢 `DistributedLock`、`JobQueueLease`、`IdempotencyInbox`、`QuotaReservation` 与 `OptimisticLock`，验证零未处理 `SQLITE_BUSY`、零重复领取、账目严丝合缝；
- **对抗性协议模糊测试（`make test-fuzz`）**：持续灌入畸形 HTTP/1.1 报文、Chunked 走私负载、超大 Gzip 炸弹、深度嵌套 JSON 炸弹、分片 WebSocket 帧与篡改 JWT/TOTP，验证零 Panic、零内存泄漏；
- **长稳浸泡与优雅排空（`make test-soak`）**：在持续 Keep-Alive 流量下并发注入 `SIGTERM`，验证在途请求零丢包且 RSS 曲线平稳；
- **本地全量 KAct CI（`make ci-kact`）**：推送前在本地通过 `kact` 完整跑通 `.github/workflows/ci.yml` 的全部 5 个 Job（纯 K 审计、命名规范巡检、单元/E2E/模糊/竞态测试、34 份 TLA+ 规约与文档站全链接/API 校验）。

### 18.2 零堆分配可观测性：W3C Trace、OTLP 与 Prometheus

生产链路追踪不引入重型 SDK 堆分配：
1. **W3C `traceparent` 透传**：`kboot_config::w3c_child_context(incoming_traceparent)`（`kboot_config.k:1334`）解析 `00-<32hex>-<16hex>-<flags>`、继承 `trace_id` 并以 OS CSPRNG 生成子 `span_id`，出站调用用 `kboot_config::w3c_format_traceparent`（`kboot_config.k:1290`）注入下游请求头；
2. **RAII `SpanGuard` 与 `OtlpBatcher`**：
   ```k
   using var span = kboot_config::span_start("orders-api", "orders.create", tc);
   // ... 执行领域命令 ...
   if !err.is_ok() { kboot_config::span_mark_error(span, err.code[..]); }
   let _ = kboot_config::span_finish_into(span, batcher);
   ```
   `kboot_config::OtlpBatcher`（`kboot_config.k:1037`）无堆抖动打包 OTLP JSON，`kboot_config::LatencyHistogram`（`kboot_config.k:697`）与 `kboot_config::metric_inc`（`kboot_config.k:630`）以亚微秒原子计数驱动 `/metrics`。

### 18.3 确定性特性开关与熔断急停（`FeatureFlagSet`）

`kboot_config::FeatureFlagSet`（`kboot_config.k:1444`）提供零外部网络延迟的渐进式灰度与应急止血：
- 启动时调用 `kboot_config::flag_load_from_config(set, cfg, "FLAG_")` 从配置装载开关；
- `kboot_config::flag_set(set, "checkout_v2", true, rollout_pct = 10)` 按 `(flag_key, subject_id)` 确定性分桶，同一用户永不在 v1/v2 间闪烁；
- 热路径 `kboot_config::flag_is_enabled(set, "checkout_v2", user_id)` O(1) 判定；
- 线上告急时调用 `kboot_config::flag_kill(set, "checkout_v2", true)` 一键急停，瞬间覆盖一切灰度比例与白名单。

### 18.4 生产诊断与应急排障手册

| 故障现象 / 巡检项 | 命令或探针端点 | 排查重点 |
| :--- | :--- | :--- |
| **发版前架构与命名规范巡检** | `kboot audit` | 确认 `kboot_routes::*` 零 SQL、命令/事件严格符合 `dotted.snake_case`、`@Table`/`@JsonName` 合规 |
| **运行环境与工具链体检** | `kboot doctor` | 检查 `klang >= 0.8.3`、SQLite3/TLS 符号与 `k.lock` 一致性 |
| **存活探针 vs 就绪探针分离** | `GET /healthz` vs `GET /readyz` | `/healthz` 仅在进程死锁时失败；收到 `SIGTERM` 或任意 `@HealthCheck` 失败时 `/readyz` 立即翻 `503` 摘流 |
| **长尾延迟飙升 / 连接池打满** | `GET /metrics` | 观察 `LatencyHistogram` p99 分桶、`PgAsyncPool` 活跃/空闲比、`Bulkhead` 排队数与 `CircuitBreaker` 状态跃迁 |
| **启动报迁移校验和漂移拒启** | `migration_checksum_drift` 日志 | 严禁篡改历史 `.sql` 文件；新增正向修正迁移，并按 `UpgradeRollback` 的扩→验→缩三阶段演进 |
| **后台任务频繁重试或僵尸接管** | 查 `_kboot_jobs.lease_epoch` | 确保 `lease_ms` 大于处理器 p99 耗时，或为长任务开启租约心跳续期 |

---

返回 **[《KBoot via K》序言与全书导览](index.md)** · 查看 **[34 份 TLA+ 形式化验证报告 →](../verification.md)**
