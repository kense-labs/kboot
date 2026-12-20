# `kboot-config`：Prometheus 指标注册表与延迟直方图

> **源码位置**：`packages/kboot-config/kboot_config.k`（L514–L707）  
> **核心职责**：零外部依赖实现开放寻址 `Metrics` 注册表（Counter / Gauge / Summary）与对数分桶 `LatencyHistogram`，输出标准 Prometheus Text Exposition 格式并自动挂载在 `GET /metrics`。

## 1. 数据结构与防溢出设计

- **`root struct Metrics`**：开放寻址哈希表按指标名索引 `MetricPoint`，支持 Counter（累计计数）、Gauge（瞬时值）与 Summary（观测样本总和 + 计数）。
- **饱和整数运算（`sat_add_i64`）**：所有 Counter 累加均使用饱和加法，高负载长运行绝不会发生 `i64` 符号翻转成负数。
- **自动指标名清洗（`sanitize_prom_name`）**：将点号、连字符等 Prometheus 非法字符规范化为下划线，保证抓取器永不报 Parse Error。
- **`struct LatencyHistogram`**：值类型微秒延迟直方图（可直接放进业务上下文或局部使用），按固定对数边界分桶记录 P50/P95/P99 延迟分布。

## 2. 完整 API 参考

| 函数 / 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `metric_inc` / `m.inc` | `inc(m, name, delta = 1) -> Metrics&` | 饱和递增 Counter 指标 |
| `metric_set` / `m.set` | `set(m, name, val) -> Metrics&` | 设置 Gauge 瞬时值（如连接池占用、积压队列深度） |
| `metric_observe` / `m.observe` | `observe(m, name, sample) -> Metrics&` | 记录业务样本值（自动维护 `_sum` 与 `_count`） |
| `metric_get` / `m.get` | `get(m, name) -> i64` | 读取当前整数值，未注册返回 `0` |
| `metrics_render_prometheus` / `m.render_prometheus` | `render_prometheus(m, out)` | 渲染完整 `# TYPE` + 指标行文本 |
| `hist_observe_us` / `h.observe_us` | `observe_us(h, us) -> LatencyHistogram&` | 向微秒延迟直方图投递一次观测 |
| `hist_render_prometheus` / `h.render_prometheus` | `render_prometheus(h, name, out)` | 输出 `_bucket{le="..."}`、`_sum` 与 `_count` 标准直方图文本 |

## 3. 生产埋点与 Prometheus 抓取示例

```k
var metrics = Metrics { .. };
var rpc_lat = kboot_config::LatencyHistogram { .. };

fn record_order_metrics(metrics: Metrics&, lat: kboot_config::LatencyHistogram&, amount_cents: i64, elapsed_us: i64) {
    let _ = metrics
        .inc("orders.created.total", 1)
        .observe("orders.amount.cents", amount_cents)
        .set("orders.inflight", 0);
    let _ = lat.observe_us(elapsed_us);
}

// 输出给 Prometheus Scraper 的文本：
var prom: u8[>..] = [];
metrics.render_prometheus(prom);
rpc_lat.render_prometheus("orders_create_duration_us", prom);
```

生成的 Prometheus 文本片段：

```text
# TYPE orders_created_total counter
orders_created_total 1
# TYPE orders_create_duration_us histogram
orders_create_duration_us_bucket{le="500"} 1
...
orders_create_duration_us_bucket{le="+Inf"} 1
orders_create_duration_us_sum 380
orders_create_duration_us_count 1
```

## 4. PromQL 生产告警规则推荐

```yaml
# 计算 5 分钟内订单创建接口 P99 延迟（微秒）
histogram_quantile(0.99, sum(rate(orders_create_duration_us_bucket[5m])) by (le))

# 监控 HTTP 5xx 错误率 > 1%
sum(rate(http_requests_5xx_total[5m])) / clamp_min(sum(rate(http_requests_total[5m])), 1) > 0.01
```

## 5. 常见陷阱

- **避免高基数指标名**：不要把 `user_id` 或 `order_id` 拼进 `name`（例如 `"order_" + id`），否则指标表会无限增长。只对有限维度（队列名、状态码、服务名）建指标。
- **`Metrics` 是 `root struct`**：在 `main()` 中创建一份 `var metrics = Metrics { .. };` 并传给 `kboot::serve_app`，不要复制它。

- 上一篇：[kboot-config · 密钥脱敏、结构化日志与 @Traced](kboot-config-observability.html)
- 教材配套：[第 5 章 · 配置审计、脱敏日志与 Prometheus](../tutorial/ch05-config-observability.html)
