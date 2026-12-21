# `kboot-config`：开放寻址配置表、`.env` 解析与启动必填校验

> **所属子包**：`packages/kboot-config/kboot_config.k`（829 行，100% Pure K）  
> **核心职责**：提供零分配开放寻址哈希配置表 `Config`、完整 `.env` 语法解析器，以及启动期一次性收集全部缺失必填项的 `ConfigReport`。

## 1. 数据结构与所有权规则

`Config` 与 `ConfigReport` 均为 `root struct`（持有紧凑字符串 Arena 与开放寻址哈希槽位），必须在 `main()` 或测试函数局部声明并按 `&` 传参：

- **自动扩容与紧凑回收**：重复覆写同名键时，`config_compact_arena` 自动压缩废弃字节碎片，避免长时间运行内存膨胀。
- **UTF-8 安全截断**：`clip_utf8` 保证键名截断不会劈裂多字节 UTF-8 字符。
- **`.env` 解析特性**：支持 `#` 注释、单引号/双引号包裹值（双引号内支持 `\n`/`\r`/`\t`/`\"` 转义）、可选 `export KEY=VALUE` 前缀与行尾注释剥离。

## 2. 完整配置与校验 API 参考

| 函数 / 流畅方法 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `config_set` / `cfg.set` | `set(cfg, key, value) -> Config&` | 写入或更新本地配置项 |
| `config_load_dotenv_str` / `cfg.load_dotenv` | `load_dotenv(cfg, content, override_existing = false) -> Config&` | 从字符串解析 `.env`；`override_existing=false` 时不覆盖已有本地键 |
| `config_load_dotenv_file` / `cfg.load_dotenv_file` | `load_dotenv_file(cfg, path, override_existing = false) -> bool` | 从磁盘读取 `.env` 文件，文件不存在返回 `false`（不崩溃） |
| `config_get` / `cfg.get` | `get(cfg, key, default_val, out)` | **环境变量优先**：`os::getenv(key)` -> 本地 `cfg` -> `default_val` |
| `config_get_override_first` / `cfg.get_override_first` | `get_override_first(cfg, key, default_val, out)` | **本地覆盖优先**：本地 `cfg` -> `os::getenv(key)` -> `default_val`（适合单元测试隔离） |
| `config_get_int` / `cfg.get_int` | `get_int(cfg, key, default_val) -> i64` | 强类型整数解析，缺失或非法数字回落 `default_val` |
| `config_get_bool` / `cfg.get_bool` | `get_bool(cfg, key, default_val) -> bool` | 识别 `1/true/yes/on` 与 `0/false/no/off`（大小写不敏感） |
| `config_require` / `cfg.require` | `require(cfg, key, report, out) -> bool` | 若键缺失或为空字符串，把键名追加到 `report` 并返回 `false` |
| `config_report_ok` / `report.ok` | `ok(report) -> bool` | 所有必填项均就绪时返回 `true` |
| `config_report_format` / `report.format_missing` | `format_missing(report, out)` | 格式化人类可读的缺失配置汇总报告 |
| `@ConfigProps` / `@ConfigKey` / `@ConfigRequired` + `cfg.bind_props` | `config_bind_props<T>(cfg, report&, out&) -> bool` | 编译期零反射强类型配置结构体自动绑定与启动期 Fail-Fast 校验（对标 Spring `@ConfigurationProperties`） |
| `config_active_profile` / `config_is_profile` | `config_is_profile(cfg, "prod") -> bool` | 读取当前部署 Profile（`KBOOT_PROFILE` -> `APP_ENV` -> `"dev"`） |
| `w3c_parse_traceparent` / `w3c_format_traceparent` / `w3c_child_context` | W3C Trace Context Level 1（`checkfree fn`） | 严格 55 字节 `00-<32hex>-<16hex>-<2hex>` 解析与子 Span 生成（已自动接入 `kboot-http`） |
| `FeatureFlagSet`（`flag_set` / `flag_kill` / `flag_is_enabled` / `flag_rollout_bucket` / `flag_load_from_config`） | `flag_is_enabled(flags, "billing.v2", subject_id) -> bool` | 纯 K 确定性灰度发布（FNV-1a 0..99 分桶）、租户白名单、紧急熔断 Kill-Switch 与 `FLAG_*` 环境变量加载 |
| `@Injectable` / `@Inject` / `@Provide` / `@ProvideSync` / `@Override` + `di_wire` / `di_resolve` | `let svc, ok = await di_wire<kboot_services::OrderService>(cfg);` | 编译期零反射依赖注入引擎：支持嵌套 `@Injectable` 服务自动装配、活动栈循环依赖检测（`DI_ERR_CYCLE`）、`@Override` 测试替身优先与依赖图 JSON 自省（经 `DiGraphResolution.tla` 证明） |
| `@Timed` / `@TimedSync` & `@AuditLog` / `@AuditLogSync` | 编译期 `wrap { await next() }` 业务 AOP 切面 | 零反射零代理的耗时与审计切面（`aop_timed_count`、`aop_timed_last_ns`、`aop_audit_count`） |

## 3. 生产级启动配置引导范式

```k
import std;
import kboot;
import kboot.prelude;
import kboot_config;

fn boot_config(cfg: Config&, db_url_out: u8[>..]&, jwt_key_out: u8[>..]&) -> bool {
    // 本地开发读取 .env，容器生产环境通过 OS 环境变量无缝覆盖
    let _ = cfg.load_dotenv_file(".env", false);

    var report = ConfigReport { .. };
    let _ = cfg.require("DATABASE_URL", report, db_url_out);
    let _ = cfg.require("JWT_SECRET", report, jwt_key_out);

    var webhook_secret: u8[>..] = [];
    let _ = cfg.require("WEBHOOK_SECRET", report, webhook_secret);

    if !report.ok() {
        var msg: u8[>..] = [];
        report.format_missing(msg);
        write_stderr(msg[..]); // 一次性输出全部缺失键，避免改一个重启一次
        return false;
    }
    return true;
}
```

## 4. 单元测试写法

```k
var cfg = Config { .. };
let _ = cfg.load_dotenv("PORT=9090\nENABLE_TLS=true\n# comment\nexport JWT_SECRET=\"s3cr3t\"\n", true);
assert(cfg.get_int("PORT", 8000) == 9090);
assert(cfg.get_bool("ENABLE_TLS", false));

var rep = ConfigReport { .. };
var got: u8[>..] = [];
var miss: u8[>..] = [];
assert(cfg.require("JWT_SECRET", rep, got) && got[..] == "s3cr3t");
assert(!cfg.require("STRIPE_KEY", rep, miss) && !rep.ok());
```

## 5. 常见陷阱

- **不要把 `.env` 提交进 Git**：只提交 `.env.example`，并让 `cfg.load_dotenv_file(".env", false)` 在 `.env` 不存在时静默跳过，由 K8s Secret / 环境变量接管。
- **`get` vs `get_override_first`**：生产默认用 `get`（OS env 最高优先级）；在单测中为避免宿主机环境变量污染，使用 `get_override_first`。

- 下一篇：[kboot-config · 密钥脱敏、结构化日志与 @Traced](kboot-config-observability.html) · [kboot-config · Prometheus 指标与直方图](kboot-config-metrics.html)
- 教材配套：[第 5 章 · 配置审计、脱敏日志与 Prometheus](../tutorial/ch05-config-observability.html)
