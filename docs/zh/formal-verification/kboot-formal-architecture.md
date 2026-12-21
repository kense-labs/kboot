# 04 · KBoot 中的形式化工程实践：38 个 `checkfree` 内核与 TLA+ 双轨闭环

生产级后端框架同时面对两类截然不同的缺陷：**单机代码级缺陷**（越界、整数溢出、除零、空解引用、状态机分支漏洞、权限绕过）与**分布式并发缺陷**（跨进程更新丢失、僵尸租约持有者、异步取消泄漏、双提交、信号丢失）。KBoot 将 **K 原生数学形式化验证**与 **TLA+ 分布式协议模型检测**组合为三层纵深防线。

---

## 1. KBoot 三层形式化纵深防线

| 防线层级 | 验证工具与机制 | 证明范围与核心价值 | KBoot 覆盖现状 |
|---|---|---|---|
| **第 1 层 · 代码级数学证明** | K 原生 `checkfree fn` / `abortfree` / `nowrap` / `requires` / `ensures` / `struct invariant` / `k verify` / `k claims` | 覆盖**全体数学输入域**（非采样测试）：零越界、零溢出、零除零、零空解引用、领域不变式与零 FFI 逃逸 | 全 12 个核心子包内置 **38 个编译器静证 `checkfree fn` 安全与协议内核**；领域模型与策略可直接叠加 `nowrap` / `requires` / `ensures` |
| **第 2 层 · 分布式协议证明** | **TLA+ / TLC 2.19**（源码行号锚定 + `.frozen` 不变量摘要 + 缺陷突变体击杀） | 穷举**跨 OS 进程、任意交错、节点崩溃、网络超时与异步 `await` 取消**下的全局状态空间 | **34 套 TLA+ 规约**（标准 + 大规模状态空间，100% 动作覆盖率，详见 [TLA+ 验证矩阵](../verification.md)） |
| **第 3 层 · 真实基础设施压测** | `make test-kpm-race` + `make test-soak` + PG16 / Redis 8 / KMQ / KFS 端到端 | 验证真实内核 Socket、SQLite WAL、PostgreSQL `FORCE RLS` 与多进程锁在高压并发风暴下的表现 | 5 进程 `kpm` 集群 **6 场并发风暴** + Keep-Alive/SSE/Gzip 长稳压测 |

**为什么两层形式化缺一不可？**
- 仅有 TLA+ 模型检测无法防止具体 K 代码中出现 `buf[i]` 越界、费用计算 `amount * bps` 溢出、或 UTF-8/邮箱校验器下标崩溃；
- 仅有单函数数学契约无法捕获“两个 OS 进程同时读到同一 `version`”或“任务在 `await` 挂起点被取消导致连接池槽位泄漏”这类跨实体交错缺陷。
- K 原生数学证明守护**每个原子动作的数学实现**，TLA+ 守护**原子动作之间的分布式交错协议**，二者通过 `anchors.sh` 源码锚点形成端到端闭环。

---

## 2. KBoot 全 12 子包 38 个编译器静证 `checkfree fn` 内核清单

KBoot 将高风险边界解析、密码学常量时间比较、SQL/Header/URL 防注入守卫、状态机跃迁与指标直方图全部下沉为编译器强制证明的 `checkfree fn`（编译期若残留任意 1 条越界检查即阻断构建）：

| 子包 | `checkfree fn` 数量 | 已静证内核函数 | 守护的安全/核心边界 |
|---|---:|---|---|
| **`kboot-auth`** | 7 | `ct_eq`、`hex_nibble`、`b64url_val`、`role_rank`、`role_at_least`、`grant_allows`、`jwks_is_fresh` | 常量时间哈希/签名比对防时序侧信道、Hex/Base64URL 解码、RBAC 权限判定、JWKS 新鲜度 |
| **`kboot-config`** | 5 | `level_name`、`hist_observe_us`、`w3c_is_lower_hex_nonzero`、`w3c_hex_nibble`、`w3c_parse_traceparent` | O(1) Prometheus 8 桶延迟直方图、W3C `traceparent` 链路头解析 |
| **`kboot-ddd`** | 4 | `clip`、`error_http_status`、`tenant_id_valid`、`tenant_epoch_check` | 定长字符串安全裁剪、领域错误→HTTP 状态映射、多租户 ID 与纪元围栏校验 |
| **`kboot-cli`** | 4 | `cli_is_valid_ident`、`cli_is_safe_str_arg`、`cli_is_valid_version_id`、`cli_is_valid_logical_name` | 脚手架代码生成器与 CLI 参数防注入校验 |
| **`kboot-validation`** | 4 | `is_valid_email_trimmed`、`is_valid_slug_trimmed`、`is_valid_uuid_trimmed`、`is_valid_alphanum_trimmed` | 128B 位掩码 LUT 邮箱、Slug、UUID 与字母数字零越界校验 |
| **`kboot-http`** | 3 | `has_ctl_header_char`、`has_ctl_header_val_char`、`path_specificity` | HTTP Header CRLF 注入拦截、路由特异性权重计算 |
| **`kboot-mesh`** | 3 | `cb_allow_token`、`cb_record_success_impl`、`cb_record_failure_impl` | 熔断器 `Closed → Open → HalfOpen` 围栏跃迁与计数核心 |
| **`kboot-orm`** | 3 | `is_safe_sql_ident`、`is_safe_sql_op`、`is_safe_sql_alias` | SQL 表名/列名/运算符/别名白名单防注入守卫 |
| **`kboot-realtime`** | 2 | `ws_is_valid_utf8`、`ws_is_valid_close_code` | RFC 6455 WebSocket 载荷 UTF-8 合法性与关闭码校验 |
| **`kboot-inertia`** | 1 | `is_safe_inertia_location` | Inertia 外部跳转防开放重定向（Open Redirect）守卫 |
| **`kboot-queue`** | 1 | `cron_parse_nonneg` | 5 字段 Cron 表达式非负整数解析 |
| **`kboot-workflow`** | 1 | `wf_is_terminal_status` | 工作流终态不可变判定 |

---

## 3. 在 KBoot 业务领域层编写可证明契约（实战范式）

推荐将**纯计算规则、资金结算、额度扣减、状态机跃迁与权限策略**从 `@CommandHandler` 的数据库 I/O 中抽离为独立纯 K 领域模块，直接赋予 `struct invariant`、`nowrap fn` 与 `requires`/`ensures`，并用 `k verify` 单独锁定证明：

```k
// domain/billing_rules.k — 纯数学领域层（零 I/O、零 FFI，直接过 k verify --cross-check）
struct QuotaAccount {
    limit: i64 = 0,
    used: i64 = 0,
    reserved: i64 = 0,
    invariant budget_ok: limit >= 0 && used >= 0 && reserved >= 0
        && used + reserved <= limit && limit <= 1000000000,
}

nowrap fn try_reserve(acc: QuotaAccount, amount: i64) -> QuotaAccount, bool
    requires positive_req: amount > 0 && amount <= 1000000000
    ensures conservation: (!result_1 && result_0.used == acc.used && result_0.reserved == acc.reserved)
        || (result_1 && result_0.used == acc.used
            && result_0.reserved == acc.reserved + amount
            && result_0.used + result_0.reserved <= result_0.limit)
{
    if acc.used + acc.reserved + amount > acc.limit {
        return acc, false;
    }
    return QuotaAccount {
        limit: acc.limit,
        used: acc.used,
        reserved: acc.reserved + amount,
    }, true;
}

nowrap fn settle_reservation(acc: QuotaAccount, reserved_amt: i64, actual_amt: i64) -> QuotaAccount
    requires valid_settle: 0 <= actual_amt && actual_amt <= reserved_amt
        && reserved_amt <= acc.reserved
    ensures non_increasing_total: result.used + result.reserved <= acc.used + acc.reserved
    ensures exact_used: result.used == acc.used + actual_amt
{
    return QuotaAccount {
        limit: acc.limit,
        used: acc.used + actual_amt,
        reserved: acc.reserved - reserved_amt,
    };
}
```

### 将原生验证接入 KBoot 项目 CI

在 KBoot 服务仓库中，将代码级数学证明与分布式 TLA+ 验证合并为统一的本地 / CI 门禁：

```sh
# 1. 对纯领域规则模块执行零依赖数学证明 + 契约防削弱锁 + 零 FFI 逃逸审计
k verify --dir domain/ --stats --check-freeze domain/verify.lock
k claims domain/billing_rules.k --json --fail-on-assumed-ffi

# 2. 对纯 K 核心包审计越界消除与安全边界（注：kboot-orm 明确包含 extern "sqlite3" 边界）
k check --bce-lines packages/kboot-auth/kboot_auth.k
k claims packages/kboot-auth/kboot_auth.k --json --fail-on-assumed-ffi

# 3. 执行全部 34 套 TLA+ 分布式并发协议证明与 5 进程竞态风暴
make verify
make test-kpm-race
```

- **领域与策略层**：追求 `default nowrap;` + `requires`/`ensures` + `struct invariant` + `--fail-on-assumed-ffi`，用数学证明彻底锁死算术溢出与不变式违约。
- **基础设施适配层**（`kboot-orm`、`kboot-http`、`kboot-queue`、`kboot-workflow`、`kboot-mesh`）：在边界解析与状态跃迁使用 `checkfree fn`，跨进程协议状态机交由 `specs/tla/*.tla` 穷举模型检验。
- **进阶底层原理**：想深入探究 34 套 TLA+ 规约的反例取证与植入突变体方法论，请参阅 [《KBoot via K》第 19 章 · 34 套 TLA+ 与反例取证](../kboot-via-k/ch19-tla-methodology-and-counterexamples.md)。
