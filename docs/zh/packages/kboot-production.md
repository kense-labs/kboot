# `kboot`：生产部署、多线程缩放、反代安全与排障清单

> **核心主题**：将纯 K 单二进制服务安全推向生产——包括 `-O3 --lto --cpu=native` 原生编译、多线程 Reactor vs `kpm` 多进程横向扩展选型、反向代理 `X-Forwarded-For` 安全边界、SQLite WAL 与 PostgreSQL 迁移策略，以及常见线上故障排查手册。

## 1. 生产构建命令（< 500 KB 零依赖单二进制）

```bash
# 全优化编译（开启 LTO 跨模块内联与目标 CPU 指令优化）
k build main.k -O3 --lto --cpu=native -o build/orders_api

# 可选 strip 剥离调试符号，进一步缩减二进制体积
strip build/orders_api
ls -lh build/orders_api
```

二进制直接静态编译所有纯 K 逻辑（HTTP、加密、JWT、校验、JSON、ORM、工作流、网格），仅动态链接系统基础 libc 与 `libsqlite3`（若使用 PostgreSQL 则连 SQLite 也不必作为生产主库）。

## 2. 并发伸缩策略：多线程 vs 多进程

| 扩展模式 | 配置方式 | 适用场景 | 注意事项 |
| :--- | :--- | :--- | :--- |
| **单进程多线程 Reactor** | `app.with_workers(4)` | CPU 密集计算、共享内存 `WsHub`/`PresenceRegistry`/`RateLimiter` | 全部工作线程通过 `pool_create_raw` 协作共享监听 socket；避免阻塞式长耗时计算占满 Reactor 线程 |
| **`kpm` 多进程集群** | `kboot.dev.kcl` `workers = 3` 或多容器副本 | 进程级故障隔离、零停机滚动发布、多核横向扩展 | 跨进程状态（Session/缓存/队列/工作流/幂等键）存入共享 SQLite WAL 或 PostgreSQL；实时广播通过 `RedisClient` 扇出 |

## 3. 反向代理（Nginx / Caddy / Cloudflare）安全配置

当 KBoot 部署在 Nginx / Envoy / ALB 后方时，务必正确配置 `with_trust_proxy`：

```k
var app = kboot::configure("OrdersAPI", "1.0.0");
let _ = app
    .with_host("127.0.0.1")      // 仅监听回环，禁止公网绕过反代直连
    .with_port(8000)
    .with_trust_proxy(true)      // 仅在受控内网反代后开启，否则客户端可伪造 X-Forwarded-For 绕过 @Throttle！
    .with_keepalive(true, 15000, 1000)
    .with_cors("https://app.kense.ai")
    .apply_config(cfg);
```

- **切忌**在直接暴露公网端口时开启 `with_trust_proxy(true)`，否则攻击者伪造随机 `X-Forwarded-For` 即可绕过 `@Throttle` IP 限流。
- 生产环境禁止使用 `with_cors("*")`，应显式列出受信任前端域名白名单。

## 4. SQLite WAL 生产调优 vs 切换 PostgreSQL

- **单机高吞吐（<= 10k 写/秒、读多写少）**：直接使用 SQLite WAL 文件（`kboot-orm` 自动启用 `journal_mode=WAL`、`synchronous=NORMAL`、`foreign_keys=ON`、`busy_timeout=5000`），配合定时调用 `kboot_orm::db_backup_to_file(db, backup_path)` 在线热备。
- **多主机横向扩展**：无需修改任何业务 SQL，直接把 `DB_PATH` 环境变量改为 `postgres://user:pass@pg-host:5432/appdb`，`kboot_orm::db_open_url` 自动走纯 K PostgreSQL v3 SCRAM-SHA-256 引擎并自动改写 `?` 占位符。

## 4.1 企业级交付资产与 KAct 本地 CI

开箱即用的生产模板与本地 CI 流水线已内置于 `deploy/` 与 `.github/workflows/ci.yml`：

- **容器与 K8s**：`deploy/Dockerfile`（多阶段 distroless 非 root 约 10 MB）与 `deploy/k8s/deployment.yaml`（`/health`、聚合 `@HealthCheck` 的 `/ready` 与 `preStop` 优雅排空）。
- **边缘代理（HTTP/2 + gzip）**：`deploy/nginx/kboot-edge.conf` 在边缘终结 HTTP/2、TLS 1.3 与 gzip 压缩，并通过长连接 HTTP/1.1 Keep-Alive（支持 `KBOOT_KEEPALIVE_*` 环境变量动态调优）与 W3C `traceparent` 转发至后端 KBoot Worker。
- **监控告警**：`deploy/monitoring/prometheus-alerts.yml` 内置连接池耗尽、RLS 脏连接驱逐、P99 延迟与就绪探针告警规则。
- **KAct 本地全量 CI 与模糊测试**：直接运行 `make ci-kact`（底层执行 `kact --strict -W .github/workflows/ci.yml -P self-hosted=-self-hosted --bind`），一键本地跑完 `kboot audit`、13 包单测、4 示例、对抗协议模糊测试（`make test-fuzz`）、28 套 TLA+ 形式化证明、5 进程 `kpm` 竞态风暴、`kboot dev` E2E 与双语文档站校对。

## 5. 上线前 8 项 CheckList

1. **纯净校验**：`make pure-k-check` 确认 0 个 C/C++ 文件混入 `packages/`。
2. **必填配置审计**：启动入口用 `ConfigReport` 校验 `JWT_SECRET`、`DATABASE_URL`、`WEBHOOK_SECRET`，缺失立即非零退出。
3. **密钥轮换就绪**：使用 `JwtKeyRing`（带 `kid`）而非单静态字符串，保留轮换窗口。
4. **反代与 TLS**：公网流量统一经由 TLS 终端反代转发至 `127.0.0.1:8000`。
5. **探针配置**：K8s Liveness 指向 `GET /healthz`，Readiness 指向 `GET /readyz`，Prometheus 抓取 `GET /metrics`。
6. **日志脱敏**：确认 `Logger` 启用 `json_format: true`，严禁直接用 `print()` 打印原始请求头。
7. **校验和迁移**：生产变更统一通过 `kboot_orm::run_migration_checked` 执行，禁止手工改线上表结构。
8. **压测与验证**：发布前执行 `make test && make test-examples && make test-e2e && make verify`。

## 6. 常见线上排障速查表

| 症状 | 高概率根因 | 快速定位与修复 |
| :--- | :--- | :--- |
| `/readyz` 返回 `503` | SQLite 磁盘满/只读权限，或 PostgreSQL 认证失败 | 检查容器卷挂载权限与 `DATABASE_URL` 凭据 |
| 大量 `429 Too Many Requests` | 位于反代后方却未开 `with_trust_proxy(true)`，全站流量共用 `127.0.0.1` 限流桶 | 确认反代覆盖 `X-Forwarded-For` 后开启 `with_trust_proxy(true)` |
| 偶发 `409 Conflict` | 并发编辑同一聚合触发 `db_cas_version` 乐观锁 | 属正常并发保护：客户端重新拉取最新版本重试 |
| 后台任务滞留 `running` | Worker 进程被 OOM 强杀，租约尚未到期 | 等待 `lease_ms` 到期由 `maintenance_tick` 自动回收，缩短过长的 `lease_ms` |

- 上一篇：[kboot · 生命周期、探针与优雅停机](kboot-lifecycle.html)
- 延伸阅读：[TLA+ 形式化验证与压测](../verification.html) · [16 项纯 K 性能基准](../benchmarks.html)
