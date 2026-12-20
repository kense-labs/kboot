# `kboot-config`: Prometheus Metrics Registry & Latency Histograms

> **Source**: `packages/kboot-config/kboot_config.k` (L514–L707)  
> **Role**: Zero-dependency open-addressed `Metrics` registry (saturating Counter, Gauge, Summary) and logarithmic `LatencyHistogram` rendered as standard Prometheus Exposition text at `GET /metrics`.

## 1. Metrics & Histogram API Reference

`Metrics` is a `root struct`; `LatencyHistogram` is a value `struct`:

| Function / Fluent Method | Signature | Behavior |
| :--- | :--- | :--- |
| `metric_inc` / `m.inc` | `inc(m, name, delta = 1) -> Metrics&` | Saturating `i64` Counter increment (never overflows/wraps negative) |
| `metric_set` / `m.set` | `set(m, name, val) -> Metrics&` | Set Gauge value |
| `metric_observe` / `m.observe` | `observe(m, name, sample) -> Metrics&` | Record Summary sample (`_sum` and `_count`) |
| `metric_get` / `m.get` | `get(m, name) -> i64` | Read current metric integer value |
| `metrics_render_prometheus` / `m.render_prometheus` | `render_prometheus(m, out&)` | Renders sanitized `# TYPE` + metric lines |
| `hist_observe_us` / `h.observe_us` | `observe_us(h, us) -> LatencyHistogram&` | Observe microsecond latency into logarithmic buckets |
| `hist_render_prometheus` / `h.render_prometheus` | `render_prometheus(h, name, out&)` | Renders `_bucket{le="..."}`, `_sum`, and `_count` |

## 2. Usage Recipe

```k
var metrics = Metrics { .. };
var lat = kboot_config::LatencyHistogram { .. };
let _ = metrics.inc("orders.created", 1).set("active_workers", 4);
let _ = lat.observe_us(420).observe_us(1500);

var prom: u8[>..] = [];
metrics.render_prometheus(prom);
lat.render_prometheus("orders_create_us", prom);
assert(find(prom, "orders_created 1") >= 0 && find(prom, "orders_create_us_count 2") >= 0);
```

- Avoid unbounded label cardinality (never embed `user_id` or `order_id` inside metric names).
- Previous: [Redacted Logs & Tracing](kboot-config-observability.html) · Textbook: [Chapter 5](../tutorial/ch05-config-observability.html)
