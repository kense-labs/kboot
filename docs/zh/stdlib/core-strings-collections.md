# K 标准库参考 · 核心、字符串、切片与集合

在开始编写 KBoot Web、ORM 与微服务代码之前，先掌握日常高频使用的 **K 标准库（`stdlib/`）** 原语会让开发事半功倍。K 内置 **188 个零外部依赖的纯 K 模块**（其中 **65 个核心模块通过 `k verify --solver builtin` 形式化验证**），按模块名直接 `import` 即可使用，无需任何第三方配置。

> 完整 188 模块手册请参阅上游 [K 标准库官方文档](https://kense-labs.github.io/klang/docs/zh/stdlib.html)。

---

## 1. 必须先掌握的 4 种数组/切片与惯用法

在 K 语言中，字符串就是 UTF-8 `u8` 字节数组。全库统一遵循以下四种类型约定：

| 类型语法 | 语义 | 在 KBoot 中的常见场景 |
| :--- | :--- | :--- |
| `u8[N]` / `u8[..N]` | 定长或定容内联缓冲（栈上分配、零堆开销） | 结构体字段（`id: u8[..63]`、`email: u8[..127]`）、`async fn` 参数 |
| `u8[>..]` | 只增动态构建缓冲 | 输出参数（`out: u8[>..]&`）、JSON 拼装、`read_file` |
| `const u8[:]` / `T[:]` | 只读 / 可写切片视图（零拷贝，任意数组隐式转换） | 函数入参（`trim(s)`、`parse_int(s)`、`find(s, sub)`） |
| `T?` 与 `val, bool` | 可空引用（`if x { ... }`）或双返回值（`let v, ok = parse_int(s);`） | 安全查找（`d.get(k)`）与无异常解析 |

**三条高频惯用法**：
- **UFCS 链式调用**：`xs.sort()`、`d.insert(k, v)`、`r.rand_range(1, 6)` 与自由函数完全等价；
- **尾随代码块**：`xs.find() { it > 3 }`、`sort(xs) { a, b => a.age < b.age }`、`each_split(line, ',') { part => ... }`；
- **显式缓冲构建**：文本写出函数均向调用方传入的 `out: u8[>..]&` 追加内容；需要新建字符串时使用 `str(a, b, ...)`。

---

## 2. `std` —— 标量、位运算、哈希、字符串与数组（`import std;`）

`std` 位于全局命名空间，无需 `std::` 前缀。

### 标量、位运算与恒定时间原语
```k
fn min<T>(a: T, b: T) -> T
fn max<T>(a: T, b: T) -> T
fn clamp<T>(x: T, lo: T, hi: T) -> T
fn abs<T>(x: T) -> T
fn next_pow2(x: i64) -> i64
fn popcount(x: u64) -> i64          // x86-64/ARM64 下单条硬件指令
fn clz(x: u64) -> i64               // 前导零个数（0 返回 64）
fn ctz(x: u64) -> i64               // 尾随零个数（0 返回 64）
fn rotl<N>(x: u32, n: N) -> u32     // 同时提供 rotr 与 u64 重载
fn byte_swap(x: u32) -> u32         // 同时提供 u16、u64
fn swap<T>(a: T&, b: T&)

// 恒定时间安全原语与防死存储消除擦除
fn ct_eq(a: const u8[:], b: const u8[:]) -> bool
fn ct_select_u64(cond: u64, a: u64, b: u64) -> u64
fn secure_zero(buf: u8[:])          // 密钥缓冲安全清零
```

### 字符串、解析、格式化与 SIMD 字节集
```k
// 解析与格式化
let n, ok = parse_int(trim(field));                 // 默认十进制（支持 2..36 进制）
let u, ok_u = parse_uint(hex_str, 16);
let f, ok_f = parse_flt("3.14159");

var out: u8[>..] = [];
format(out, "order=", id, " cents=", amount);       // 高速内建格式化
format_int(out, 255, 16, 4, '0');                   // "00ff"
format_flt(out, 12.345, 2);                         // "12.35"

// 零拷贝切片与分割（直接返回指向原串的只读视图）
let clean = trim(raw);                              // 另有 trim_start、trim_end
let k, v, found = split_once(header_line, ':');     // 等价于 Go 的 strings.Cut
each_split(csv_line, ',') { part => handle(trim(part)); };
let idx = find(url, "://");                         // 未找到返回 -1（另有 rfind）
let ok_p = starts_with(path, "/v1/") && ends_with(path, ".json");
join(out, parts, ", ");
format_replaced(out, text, "\r\n", "\n");

// ASCII 分类（随 import std 自动引入 ascii::）与 UTF-8
ascii::is_digit(c); ascii::is_alpha(c); ascii::is_alnum(c); ascii::hex_value(c);
each_utf8(text) { cp => ... };
push_utf8(out, 0x1F680);

// SIMD 加速多字节搜索（x86-64 SSE2/SSSE3，ARM64 NEON 每次 64 字节）
let delims = byte_set(",\"\n");                     // 放在循环外构造一次即可！
let pos = find_any(payload, delims);
```

### 数组查找、排序、哈希与随机数
```k
let hit = items.find() { it.amount > 100 };         // 返回 Item? 引用
let pos = position(ids, target_id);                 // 未找到返回 -1（另有 contains）
let n_ok = count(orders) { it.status == "paid" };   // 另有 any、all、sum
let idx, exists = binary_search(sorted_ids, target_id);

let big = filter(orders) { it.amount > 1000 };
let totals = map(orders) { it.amount };
sort(orders) { a, b => a.amount < b.amount };       // 另有 stable_sort、reverse、dedup

let h = hash_combine(hash(org_id), hash(user_id));
var r = rng { os.random_seed() };
let dice = r.rand_range(1, 6);                      // 无取模偏差的 [1, 6] 均匀分布
```

---

## 3. `dictionary<K, V>`、`slot_pool<T>` 与 `exception`

### `dictionary`（`import dictionary;`）
开放寻址 2 次幂哈希表，线性探测、31 位哈希标签与后移删除（2/3 负载因子扩容）：

```k
import std;
import dictionary;

var counts = dictionary<const u8[:], i64> {};
counts.reserve(128);
each_split(text, ' ') { word =>
    counts.update(word, 0) { it += 1; };            // 单次查找：不存在则插入 0 并原地递增
};
let n = counts.get("kboot");
if n { print("count=", n, "\n"); }                  // 在下一次修改 counts 之前结束使用 n
counts.each() { k, v => print(k, ":", v, "\n"); };
```

> **借用活跃度提示**：因为 `insert`/`update` 可能触发扩容，指向表内的引用（如 `get` 结果）必须在下一次修改表前用完；若需查改合一，直接使用单次查找的 `counts.update(k, default) { ... }`。

### `slot_pool<T>` 与 `slice_pool<T>`（`import slot_pool;` / `import slice_pool;`）
提供稳定、可复用的槽位与切片池（`root struct slot_pool<T>`），用于会话表、图结构与实体注册表：`alloc_ref`/`alloc_index` 分配稳定句柄，`free`/`recycle_all` O(1) 复用内存。

### `exception`（`import exception;`）
基于 `return ... from` 实现的编译期受检类型化异常（无运行时栈展开表开销）：
```k
import exception;

fn parse_port(s: const u8[:]) -> i64 {
    let p, ok = parse_int(s);
    if !ok || p <= 0 || p > 65535 { exception::throw(str("invalid port: ", s)); }
    return p;
}

exception::try<u8[]>(fn() { let _ = parse_port("99999"); }) { err =>
    print("caught: ", err, "\n");
};
```
*（在 KBoot 业务层与接口层中，优先返回 `kboot_ddd::DomainError`，以便自动确定性映射为 RFC 9457 HTTP 状态码。）*

---

## 4. 何时用 K 标准库，何时用 KBoot

| 开发需求 | 直接用 K 标准库（`stdlib/`） | 使用 KBoot（`packages/`） |
| :--- | :--- | :--- |
| 字符串切分、解析、排序、字典 | `std`、`dictionary`、`slot_pool` | KBoot 直接构建在其之上 |
| HTTP 路由、校验、限流、OpenAPI | 底层 `http.*` | `kboot-http` + `kboot-validation`（编译期 `@Get`/`@Post`、422、`@Throttle`） |
| SQLite / PostgreSQL、事务、外箱 | 底层 `sql` / `net.pgwire` | `kboot-orm`（`@Table`、64 槽 LRU、`TxGuard`、`PgAsyncPool`、RLS） |
| 鉴权、JWT 轮换、Argon2id、TOTP | 底层 `crypto.*` | `kboot-auth`（64 槽 HMAC 中态、加固 JWT、TOTP 围栏、JWKS 墓碑） |

---

下一篇：**[K 标准库参考 · OS、时间、JSON 与常用编解码 →](os-time-json-encoding.md)**
