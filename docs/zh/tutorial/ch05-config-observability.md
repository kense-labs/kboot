# 第 5 章：配置审计、自动脱敏日志、AOP 追踪与 Prometheus 指标

> 本章目标：构建符合 12-Factor 生产规范的可观测底座——使用 `Config` + `ConfigReport` 在启动第 1 毫秒一次性报告全部缺失必填项，利用 `Logger` 与 `redact_secrets` 防止密钥/JWT 泄漏到日志，结合 `@Traced` / `@TracedSync` 进行零侵入耗时追踪，并暴露标准 `/metrics` Prometheus 文本接口。

## 5.1 配置分层优先级与 Fail-Fast 必填审计

很多线上事故源于“少配了一个 `STRIPE_SECRET`，服务却正常启动，直到半夜用户下单才报 500”。`kboot-config` 通过 `Config`（开放寻址哈希表 + `.env` 解析器）与 `ConfigReport` 在启动阶段一次性收集**全部**缺失配置，避免改一个重启一次：

```k
var cfg = Config { .. };
// 1. 加载本地 .env（override_existing=false：环境变量优先于 .env）
let _ = cfg.load_dotenv_file(".env", false);

// 2. 启动期必填审计：一次性校验所有关键密钥
var report = ConfigReport { .. };
var jwt_secret: u8[>..] = [];
var db_url: u8[>..] = [];
var webhook_secret: u8[>..] = [];

let _ = cfg.require("JWT_SECRET", report, jwt_secret);
let _ = cfg.require("DATABASE_URL", report, db_url);
let _ = cfg.require("WEBHOOK_SECRET", report, webhook_secret);

if !report.ok() {
    var msg: u8[>..] = [];
    report.format_missing(msg);
    write_stderr(msg[..]); // 一次列出全部缺失键名
    exit(1);
}

// 3. 带默认值的强类型读取
let port = cfg.get_int("PORT", 8000);
let trust_proxy = cfg.get_bool("TRUST_PROXY", false);
```

`Config` 读取规则说明：
- `cfg.get(key, default_val, out)`：优先读取操作系统环境变量 `os::getenv`，其次查 `.env` 内存表，最后回落 `default_val`。
- `cfg.get_override_first(key, default_val, out)`：优先读取通过 `cfg.set(...)` 或 `.env(override=true)` 注入的值，适合测试隔离与显式覆写。

## 5.2 自动密钥脱敏（`redact_secrets`）与结构化 `Logger`

打印外部请求错误、重试报文或上游响应时，极易不慎把鉴权凭证打入 stdout。`kboot_config::Logger` 在每条日志格式化前都会自动调用 `kboot_config::redact_secrets`，原生识别并遮蔽 **8 类高危凭据模式**（含 URL 编码空格 `%20`/`%09`/`+` 与 JSON 转义引号场景）：

1. `Bearer <token>` -> `Bearer [REDACTED]`
2. `Basic <credentials>` -> `Basic [REDACTED]`
3. `sk-...`（Stripe / OpenAI 密钥前缀）
4. `ksac_...` / `ks_...` / `oa_...`（Kense / OAuth 令牌前缀）
5. `ghp_...`（GitHub Personal Access Token）
6. `eyJ...`（长度 >= 20 的裸 Base64url JWT）

```k
let logger = Logger {
    component: "billing_api",
    min_level: kboot_config::LOG_INFO, // DEBUG(10) / INFO(20) / WARN(30) / ERROR(40)
    json_format: true,                 // 生产用 JSON Lines；本地开发可设 false
};

// 即使误传了含 Bearer 或 sk- 的调试字符串，输出中也会被强制替换为 [REDACTED]
logger.info("upstream retry header=Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig key=sk-live_999", req.trace_id[..]);
```

同时，纯文本模式会自动调用 `append_log_plain_sanitized` 过滤控制字符与换行符，杜绝 **CRLF 日志注入伪造（Log Forging）**。

## 5.3 编译期 AOP 耗时追踪：`@Traced` 与 `@TracedSync`

无需手写重复的 `let t0 = now_ns(); defer { ... }`，`kboot-config` 提供编译期函数包装装饰器 `@Traced`（异步优先默认）与 `@TracedSync`（同步逃生口）：

```k
@Traced("billing.calculate_invoice")
fn calculate_invoice(amount_cents: i64, tax_bps: i64) -> i64 {
    return amount_cents + (amount_cents * tax_bps) / 10000;
}
```

运行时可通过原子计数器查询或开关日志输出：
- `kboot_config::trace_set_logging_enabled(true)`
- `kboot_config::trace_get_call_count()`
- `kboot_config::trace_get_last_duration_us()`

## 5.4 Prometheus 指标与对数延迟直方图

`Metrics`（`root struct`）提供饱和加法（防止 `i64` 溢出回绕）的 Counter、Gauge、Summary，搭配 `LatencyHistogram` 可直接输出标准 Prometheus Exposition Text Format，并由 `kboot::serve_app` 自动挂载在 `GET /metrics`：

```k
var metrics = Metrics { .. };
var http_lat = kboot_config::LatencyHistogram { .. };

// 业务埋点（支持链式调用）
let _ = metrics
    .inc("orders_created_total", 1)
    .set("active_db_connections", 4)
    .observe("order_amount_cents", 4900);

let _ = http_lat.observe_us(380).observe_us(1450);

// 渲染 Prometheus 文本（自动通过 sanitize_prom_name 清洗非法指标名字符）
var prom: u8[>..] = [];
metrics.render_prometheus(prom);
http_lat.render_prometheus("orders_handler_duration_us", prom);
```

## 5.5 生产告警推荐阈值

| 指标 | 类型 | 建议告警阈值 | 排障入口 |
| :--- | :--- | :--- | :--- |
| `http_requests_5xx_total` 速率 | Counter | > 1% 持续 5m | 检查结构化日志 `trace_id` + DB `busy_timeout` |
| `orders_handler_duration_us` P99 | Histogram | > 50,000 us (50ms) | 检查 `db_cache_misses` 与慢查询索引 |
| `_kboot_outbox` `pending` 积压 | Gauge | > 500 持续 3m | 检查下游 Webhook 熔断器与中继 Worker |
| `_kboot_jobs` `failed` 死信数 | Gauge | > 0 增量突增 | 检查 `last_error` 后用 `job_replay_dead_letter` 重放 |

## 5.6 动手练习

1. 在 `examples/saas_console/` 中增加必填配置项 `ADMIN_EMAIL`，在未设置环境变量时启动程序，观察 `ConfigReport` 输出的完整缺失清单。
2. 编写单测验证 `kboot_config::redact_secrets` 对 URL 编码形式 `Bearer%20eyJhbGciOiJIUzI1NiJ9.aaa.bbb` 与 JSON 转义形式 `\"Bearer secret123\"` 同样能准确脱敏。

- 上一章：[第 4 章 · ORM 引擎、迁移校验、CAS 与事务外箱](ch04-orm-transactions.html)
- 下一章：[第 6 章 · 实时协同（WebSocket/SSE/Presence）与 Inertia v2](ch06-realtime-inertia.html)
- 延伸参考：[kboot-config 配置加载](../packages/kboot-config.html) · [kboot-config 脱敏日志与追踪](../packages/kboot-config-observability.html) · [kboot-config Prometheus 指标](../packages/kboot-config-metrics.html)
