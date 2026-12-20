# `kboot-ddd`：值对象（`EntityId` / `Email` / `Slug` / `Money`）与高速追踪 ID

> **源码位置**：`packages/kboot-ddd/kboot_ddd.k`（L35–L148, L298–L463）  
> **核心职责**：用强类型、零堆分配、构造即校验的值对象消除“原始字符串/浮点数滥用”（Primitive Obsession），同时提供高吞吐线程局部 `fast_trace_id` 与安全时间/UUID 工具。

## 1. 值对象完整 API 参考

| 值对象 / 类别 | 函数 / 方法 | 签名 | 校验与不变量 |
| :--- | :--- | :--- | :--- |
| **`EntityId`** | `entity_id_new` | `entity_id_new(prefix) -> EntityId` | 生成 `<prefix>_<uuid/rand>`，定长 `u8[..63]` |
| **`EntityId`** | `entity_id_from` | `entity_id_from(raw) -> EntityId, bool` | 拒绝空串、超长（>63B）与 ASCII 控制字符（`has_ctl_byte`） |
| **`EntityId`** | `entity_id_eq` / `a.eq` | `eq(a, b) -> bool` | 语义相等比较 |
| **`Email`** | `email_parse` | `email_parse(raw) -> Email, bool` | 去除首尾空白、全转小写、校验单 `@` 与合法域名段 |
| **`Slug`** | `slug_parse` | `slug_parse(raw) -> Slug, bool` | 仅允许小写字母、数字与非首尾/非连续连字符 `-` |
| **`Money`** | `money_new` | `money_new(amount_minor, currency) -> Money, bool` | 整数最小单位（如分），要求 3 位大写 ISO 货币码（如 `"USD"`、`"CNY"`） |
| **`Money`** | `money_add` / `a.add` | `add(a, b) -> Money, DomainError` | **防跨币种错算** + **防 `i64` 溢出**，违背返回 `err_invariant` |
| **`Money`** | `money_sub` / `a.sub` | `sub(a, b) -> Money, DomainError` | 同币种安全减法 + 防下溢 |

## 2. 时间、UUID v4 与零锁高速 `fast_trace_id`

| 工具函数 | 签名 | 性能与用途 |
| :--- | :--- | :--- |
| `clip` | `clip(s, cap) -> const u8[:]` | 安全截断切片至定长字段容量（如 `clip(raw, 127)`） |
| `now_ms` / `now_sec` | `now_ms() -> i64` / `now_sec() -> i64` | 统一 Unix 毫秒/秒时间戳 |
| `uuid_v4` | `uuid_v4(out)` | 标准 RFC 4122 随机 UUID v4 字符串 |
| `new_id_str` | `new_id_str(prefix, out)` | 带前缀的唯一 ID 写入动态缓冲 |
| `fast_trace_id` | `fast_trace_id(prefix, out)` | 线程局部 PRNG（`fast_rng_next`）零锁生成追踪 ID，实测 **> 30M ops/s** |
| `fast_trace_id_trc` | `fast_trace_id_trc() -> u8[..63]` | 直接返回 `trc_<hex>` 定长栈字符串，供 HTTP 请求热路径使用 |

## 3. 金融安全金额计算与值对象校验示例

```k
import kboot.prelude;
import kboot_ddd;

fn checkout_total(subtotal_cents: i64, shipping_cents: i64, currency: const u8[:]) -> Money, DomainError {
    let sub, ok1 = kboot_ddd::money_new(subtotal_cents, currency);
    let ship, ok2 = kboot_ddd::money_new(shipping_cents, currency);
    if !ok1 || !ok2 {
        return Money { .. }, kboot_ddd::err_validation("currency", "invalid ISO-4217 3-letter currency");
    }
    return sub.add(ship);
}

// 单元测试：证明跨币种运算与非法邮箱在入口即被拦截
let usd, _ = kboot_ddd::money_new(2500, "USD");
let eur, _ = kboot_ddd::money_new(500, "EUR");
let _, cross_err = usd.add(eur);
assert(!cross_err.is_ok() && cross_err.http_status() == 422);

let em, em_ok = kboot_ddd::email_parse("  Roy@Kense.AI ");
assert(em_ok && em.raw[..] == "roy@kense.ai");

let _, bad_slug = kboot_ddd::slug_parse("-bad--slug-");
assert(!bad_slug);
```

## 4. 工程最佳实践

- **永远不要用 `f64` 存储资金金额**：所有价格、折扣、退款、账户余额均使用 `Money` 或 `i64` 整数分（`amount_cents`），只在 UI 展示层格式化小数点。
- **使用 `fast_trace_id_trc()` 替代热路径 `uuid_v4()`**：对于每秒数万 QPS 的 HTTP 请求追踪 ID，线程局部无锁 PRNG 避免每次请求调用 OS 熵池的系统调用开销；加密令牌/API Key 请改用 `kboot_auth::generate_token`（底层调用 OS CSPRNG `fill_secure_random`）。

- 上一篇：[kboot-ddd · 装饰器、限界上下文与聚合](kboot-ddd.html)
- 下一篇：[kboot-ddd · DomainError、UnitOfWork 与领域事件](kboot-ddd-errors-uow.html)
