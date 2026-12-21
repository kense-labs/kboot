# `kboot-config`：自动密钥脱敏、结构化日志与编译期 AOP 追踪

> **源码位置**：`packages/kboot-config/kboot_config.k`（L306–L512, L708–L758）  
> **核心职责**：内建 8 类高危凭据自动遮蔽引擎 `redact_secrets`、防 CRLF 注入的结构化 `Logger`，以及编译期函数耗时包装装饰器 `@Traced` / `@TracedSync`。

## 1. `redact_secrets` 覆盖的 8 类凭据模式

无论业务代码或错误堆栈中混入何种凭据，`kboot_config::redact_secrets(input, out)` 均以单遍线性扫描（零正则、零回溯 ReDoS 风险）精准替换为 `[REDACTED]`：

| 模式类别 | 匹配规则 | 脱敏结果示例 | 特殊对抗覆盖 |
| :--- | :--- | :--- | :--- |
| **HTTP Bearer** | `Bearer <tok>`（大小写不敏感） | `Bearer [REDACTED]` | 覆盖 `%20`/`%09`/`+` URL 编码空格与 `\"tok\"` JSON 转义引号 |
| **HTTP Basic** | `Basic <b64>`（大小写不敏感） | `Basic [REDACTED]` | 覆盖 URL 编码与引号包裹场景 |
| **Stripe / OpenAI** | `sk-...` | `[REDACTED]` | 词边界起点校验，防误伤普通单词 |
| **Kense / OAuth** | `ksac_...`、`ks_...`、`oa_...` | `[REDACTED]` | 覆盖 Kense 生态全部服务账号与 OAuth 令牌 |
| **GitHub PAT** | `ghp_...` | `[REDACTED]` | 覆盖经典个人访问令牌 |
| **裸 JWT** | `eyJ...`（总长度 >= 20 字节） | `[REDACTED]` | 即使脱离 `Bearer` 前缀直接打印也能拦截 |

## 2. `Logger` 结构体与日志级别常量

```k
struct Logger {
    component: u8[..63] = "kboot", // 模块/组件名（非 service！）
    min_level: i32 = 20,          // LOG_DEBUG(10) / LOG_INFO(20) / LOG_WARN(30) / LOG_ERROR(40)
    json_format: bool = true,     // true=JSON Lines；false=单行防注入文本
}
```

| 函数 / 方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `redact_secrets` | `redact_secrets(input, out)` | 纯函数脱敏扫描器，可直接用于审计日志与错误上报前清洗 |
| `log_format` | `log_format(logger, level, msg, trace_id, out)` | 将日志格式化至输出缓冲（自动执行 `redact_secrets` 与控制字符转义） |
| `log_emit` | `log_emit(logger, level, msg, trace_id)` | 低于 `min_level` 直接返回，否则输出至标准输出 |
| `logger.debug` / `.info` / `.warn` / `.error` | `info(logger, msg, trace_id = "")` | 4 个便捷级别方法 |

### JSON Lines 与防日志伪造示例

```k
let logger = Logger {
    component: "orders_api",
    min_level: kboot_config::LOG_INFO,
    json_format: true,
};
// 即使误把 Authorization 头或换行符拼进 msg，输出依然是安全单行 JSON 且密钥被替换为 [REDACTED]
logger.warn("upstream 502 header=Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig\nFAKE_LINE", req.trace_id[..]);
```

## 3. 编译期 AOP 追踪：`@Traced` 与 `@TracedSync`

无需手写样板计时代码，给任意函数贴上 `@Traced("span.name")`（默认异步）或 `@TracedSync("span.name")`（同步），编译器在函数进入与退出时自动插入纳秒级计时与原子计数统计：

```k
@Traced("billing.compute_tax")
fn compute_tax(subtotal_cents: i64, bps: i64) -> i64 {
    return (subtotal_cents * bps) / 10000;
}
```

| 控制与观测函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `trace_set_logging_enabled` | `trace_set_logging_enabled(enabled: bool)` | 动态开启/关闭 Span 实时日志打印 |
| `trace_is_logging_enabled` | `trace_is_logging_enabled() -> bool` | 查询当前 Span 日志开关状态 |
| `trace_get_call_count` | `trace_get_call_count() -> i64` | 进程内 `@Traced` 累计调用次数（线程安全原子计数） |
| `trace_get_last_duration_us` | `trace_get_last_duration_us() -> i64` | 最近一次 Span 执行微秒耗时 |
| `trace_record_span` | `trace_record_span(label, start_ns)` | 手动记录自定义区段耗时 |
| `SpanGuard`（`using` RAII） | `using var sp = span_start(svc, name, tc)` / `span_finish_into(sp, batch)` | 自动在作用域退出或取消时封存 `end_ns` 并写入 `OtlpBatcher` |
| `@HealthCheck` / `@HealthCheckSync` | `@HealthCheck("upstream") async fn kboot_health::...(ctx) -> bool` | 编译期 Actuator 就绪探针，由 `/ready` 自动聚合返回 `200` / `503` |

## 4. 单元测试写法

```k
var safe: u8[>..] = [];
kboot_config::redact_secrets("Authorization: Bearer%20eyJhbGciOiJIUzI1NiJ9.aaa.bbb key=sk-live_42 ghp_xyz987", safe);
assert(find(safe, "sk-live_42") < 0 && find(safe, "ghp_xyz987") < 0 && find(safe, "eyJhbGciOi") < 0);
assert(find(safe, "[REDACTED]") >= 0);

let l = Logger { component: "test", min_level: kboot_config::LOG_INFO, json_format: true };
var line: u8[>..] = [];
kboot_config::log_format(l, kboot_config::LOG_INFO, "token=sk-secret", "trc_1", line);
assert(find(line, "sk-secret") < 0 && find(line, "\"trace_id\":\"trc_1\"") >= 0);
```

- 上一篇：[kboot-config · 配置加载与必填校验](kboot-config.html)
- 下一篇：[kboot-config · Prometheus 指标与告警](kboot-config-metrics.html)
