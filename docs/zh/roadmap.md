# KBoot × Kense OS 架构演进与落地路线图

本文档记录 KBoot 与 Kense OS（`M0`–`M6`）对齐的能力边界、已完成交付项、实时端到端验证证据与形式化证明状态。

## 1. 职责边界：复用 Kense OS 基础设施，不重复造轮子

| 领域 | Kense OS 基础设施 | KBoot 框架职责 |
| :--- | :--- | :--- |
| 边缘路由 / TLS / HTTP/2 / gRPC / MaaS | `kfik` | 上游 HTTP/1.1 + WebSocket + SSE + 健康探针 + `kboot export:kfik` ACL 导出 |
| 流式消息总线（2.17M msg/s） | `kmq` | `kboot-orm` 事务外箱 + `kboot-mesh` 原子消费位点账本（`stream_consume_atomic`） |
| 对象与制品存储 | `kfs` | SHA-256 制品完整性校验（`artifact_verify_sha256`）与流式校验 |
| 编排与本地多服务开发 | `k3s` + `kact` | `kboot audit` + `kboot doctor` + `kboot export:kact` 清单导出 |
| 统一身份与权限 | `KAuth` + `KPolicy` | `kboot-auth` 纯 K ES256 JWKS + `ProjectPolicyGate` 逐请求租户鉴权 |

## 2. 已完成交付与验收矩阵（M0–M6 核心底座）

| 阶段 | KBoot 子包 | 已实现能力与核心 API | 验证与证明 |
| :--- | :--- | :--- | :--- |
| **Phase 1（M0–M1）** | `kboot-ddd` | `ProjectScope` 强校验（防路径遍历与注入）、`tenant_epoch_check` 撤权/旧页拦截、`AuditEntry`、`MeterReceipt` | `kboot-ddd` 单测 + `test_e2e_platform` |
| **Phase 1（M0–M1）** | `kboot-orm` | 进程共享堆 `DbPool`、PG16 RLS、SHA-256 链式审计与零密钥留存封存导出（`audit_export_sealed_json`）、幂等计量、`pg_format_vector`、嵌套 Savepoint 事务传播（`TxScope`/`db_tx_nested`）、自动回滚测试夹具、SHA-256 防漂移迁移、分布式迁移租约锁 + Expand/Verify/Contract 跨版本升级回退 + 两阶段额度账本（`QuotaLedger`）、**原生异步 PG v3 SCRAM-SHA-256（`PgAsyncConn`/`pg_connect_scram_only_async`/`pg_exec_simple_async`）与 `using` 守卫（`db_open_using`/`db_pool_open_using`/`db_stmt_using`/`PoolLease`/`TxGuard`/`MigrationLockGuard`）** | **实时 PG16 RLS + 原生异步 SCRAM-SHA-256 + `using` 守卫自动回滚/释放 E2E**（`make test-pg-rls`）+ **`TenantPoolIsolation` / `NestedTxSavepoint` / `MigrationLedger` / `UpgradeRollback` / `QuotaReservation`** |
| **Phase 1（M1）** | `kboot-auth` | 纯 K ECDSA P-256 JWT、RFC 7517 `JwksKeyRing`、`ProjectPolicyGate`、OAuth2 PKCE S256、CSRF 防护、KVault `OPS-01` 零重启双钥轮换环（`ServiceCredentialRing`） | `kboot-auth` 单测 + **`ServiceCredentialRotation.tla`**（290 大规模状态 PASS，3 突变体全杀） |
| **Phase 1（M0）** | `kboot-cli` | `kboot audit [--workspace]`（全工作区 `vendor/kboot` 扫描）、`kboot export:kact`、`kboot export:kfik`、`kboot db:migrate [--dry-run]`、`kboot db:status`、`kboot db:seal` | `kboot-cli` 单测 + 原生二进制实测 |
| **Phase 2（M2–M3）** | `kboot-http` | W3C `traceparent` 与 `ProjectScope` 透传、纯 K RFC 8446 TLS 1.3 + mTLS + 双缓冲 `TlsCertStore`、Actuator 运维探针、编译期 TS SDK、Byte-Range（`206`/`416`/`304`）、`obs_wrap_handler`、**Async-First 原生非阻塞网络栈（`@Get`..`@Route`（同步逃生口 `@GetSync`..`@RouteSync`）`、`Request`/`Response`/`AsyncHttpCall`、`AsyncServerHandle`/`AsyncPeerLease` 优雅停机排空、`client_call_async`、原生异步 TLS 1.3 mTLS 与 SSE）与 `using` 守卫（`TcpSocket`/`TlsCertStore`/`ReactorGuard`）** | `kboot-http` & `test_async_and_using` 单测 + **实时 `tasks::join3` 并发扇出、优雅停机排空与异步 TLS 1.3 mTLS E2E** + **`TlsCertRotation` / `AsyncTaskCancelDispose` / `AsyncServerShutdownDrain`** |
| **Phase 2（M2–M3）** | `kboot-realtime` | 租户 WS 隔离与撤权踢除、L1+L2 `LayeredCache` + SingleFlight、双向 WS 隧道代理、**Async-First `AsyncRedisClient`/`AsyncLayeredCache`（`redis_connect_async`/`layered_cache_*_async`/`ws_tunnel_relay_frame_async`）与 `using` 守卫（`RedisClient`/`AsyncRedisClient`/`WsTunnelGuard`）** | `kboot-realtime` 单测 + **实时异步 Redis 8 + 双向 WS 隧道 E2E** + `WsHubLifecycle` + `LayeredCacheInvalidation` |
| **Phase 2（M3–M4）** | `kboot-mesh` | `stream_consume_atomic`、`JwksRemoteCache`、实时 KMQ REST、纯 K AWS SigV4 KFS 客户端、`otlp_batch_flush_http`、流式 SSE LLM 客户端、RAG、纯 K SMTP/HMAC Webhook、**Async-First 取消安全熔断器（`using var cb = cb_handle_new(...)` + `mesh_call_async`）及原生异步 KMQ/KFS/OTLP/LLM SSE API** | `kboot-mesh` 单测 + **实时 `tasks::timeout` 取消 HalfOpen 探针零泄漏 + 异步 KMQ/KFS/LLM SSE E2E** + **`StreamConsumerOffset` / `AsyncFanoutTimeout`** |
| **Phase 3（M5）** | `kboot-config` | `OtlpBatcher`、Prometheus 指标、脱敏诊断快照、动态日志级别、`MdcContext`、**微秒延迟直方图 `LatencyHist` 与 KMQ 消费积压告警评估器 `obs_check_lag_alert`** | `kboot-config` 单测 + 实时 OTLP 批量上报 E2E |
| **Phase 4（M6）** | `kboot-workflow` / `kboot-queue` | AI/Agent 预算围栏与协同取消（`wf_budget_charge`/`wf_run_guarded_step`）、KTrain 检查点引擎、KAgent 不可变决策执行器、**`@Job` + `JobLeaseGuard` 取消自动归还租约、`@WorkflowDef` + `wf_wait_signal_async` + `WorkflowRunGuard`** | `kboot-workflow` / `kboot-queue` / `test_async_and_using` 单测 + **`WorkflowBudgetCancel` / `AsyncJobLeaseCancel`** |

## 3. 一键复现全套验证

```bash
# 1. 纯 K 门禁 + 锁文件 + 13 子包单测 + 4 示例项目 + 原生多线程 E2E + CLI 构建
make pure-k-check lock test test-examples test-e2e build-cli

# 2. 实时 PostgreSQL 16 SCRAM-SHA-256 + FORCE RLS 单连接池隔离 E2E
make test-pg-rls

# 3. 实时 Redis 8 + 实时 KMQ + 实时 KFS（SigV4）Kense OS 基础设施联动 E2E
make test-live-infra

# 4. 23 套 TLA+ 形式化验证（标准规模 + 大规模状态空间 + 代码行号锚点）
make verify
make verify-large

# 5. 5 进程 kpm 竞态风暴 + kboot dev 热重载 E2E
make test-kpm-race && make test-dev-server

# 6. 工程红线审计（Pure-K / 零 vendor / 4-Layer DDD）
./build/kboot audit --dir .
```
