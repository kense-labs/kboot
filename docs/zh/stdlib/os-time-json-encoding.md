# K 标准库参考 · OS、时间、JSON 与常用编解码

后端服务每天都要读配置文件、解析 JSON、格式化 RFC 3339 时间戳、响应 `SIGTERM` 信号以及编解码 Base64/Hex/CSV。本篇汇总 KBoot 应用中最常用的 `os`、`time`、`json`、`base64`、`hex`、`csv`、`binary` 与 `regex` 核心接口。

---

## 1. `os` —— 文件、原子写、单调时钟、环境变量与信号（`import os;`）

`os` 核心函数同时导出在全局与 `os::` 命名空间（如 `os::read_file`、`os::wait_cancel_async`）：

### 文件读写、原子替换与流式读取
```k
// 整文件读写与崩溃安全原子替换（写临时文件 + rename，绝不出现半截文件）
var buf: u8[>..] = [];
let ok_r = read_file("config.env", buf);
let ok_w = write_file_atomic("state.json", buf[..]);
let _    = sync_file("state.json");                     // fsync / F_FULLFSYNC / FlushFileBuffers

// 目录操作与临时目录
make_dir_all("data/backups");                           // 等价于 mkdir -p
var tmp: u8[>..] = [];
create_temp_dir("kboot_", tmp);
remove_dir_all(tmp[..]);                                // 迭代删除，绝不跟随符号链接

// 有界流式读取（离开作用域自动关闭文件句柄）
let ok = with_read_file("large.log") { read =>
    var chunk: u8[>..] = [];
    loop {
        let n = read(chunk);                            // 每次最多 64 KiB；0 = EOF，-1 = 出错
        if n <= 0 { break; }
        process(chunk[..]);
        chunk.clear();
    }
};

// 非阻塞异步文件与子进程
let ok_a = await read_file_async("payload.json", buf);
let rc   = await spawn_async("ls -la", "out.log", "err.log", 5000);
```

### 环境变量、单调时钟、安全随机与优雅停机信号
```k
var port_str: u8[>..] = [];
if env("PORT", port_str) { ... }
let argv = args();                                      // argv[0] 为可执行文件路径

// 墙钟 vs 单调时钟（测延迟与超时务必用 clock_ns()！）
let wall_ns = time_ns();                                // Unix 纪元纳秒
let mono_ns = clock_ns();                               // 单调递增纳秒（免疫 NTP 校时回跳）
let _ = await delay_ms(100);                            // 可取消异步定时器（0=到期，-1=取消）

// 操作系统 CSPRNG（arc4random_buf / getrandom / BCryptGenRandom）
var secret: u8[32] = [0; 32];
let ok_rng = random_bytes(secret[..]);

// POSIX SIGINT/SIGTERM 取消与 SIGHUP 热重载
install_cancel_handlers();
if is_cancelled() { ... }
if reload_requested() { clear_reload(); reload(); }
// 零轮询异步等待取消信号（可与 tasks::select2 组合）：
let _ = await wait_cancel_async();
```

---

## 2. `time` —— 纯 K UTC 日历与 RFC 3339（`import time;`）

无外部时区数据库依赖，支持 64 位年份范围（1970–2100+）：

```k
import time;

let now_sec = time::now_unix();
let dt = time::utc_datetime();                          // UtcDateTime { year, month, day, hour, minute, second, weekday, nano }

var iso: u8[>..] = [];
let _ = time::format_rfc3339(now_sec, iso);             // "2026-12-21T14:30:00Z"

var parsed_sec: i64 = 0;
let ok = time::parse_rfc3339("2026-12-21T22:30:00+08:00", parsed_sec);
```

---

## 3. `json` —— 三种零依赖读写方式（`import json;`）

### 方式 A：零分配流式写入器（构造响应最快）
```k
import json;

var out: u8[>..] = [];
out.push('{');
json::format_key(out, "id");    json::format_string(out, order.id[..]);
out.push(',');
json::format_key(out, "cents"); json::format_int(out, order.amount_cents);
out.push('}');
```

### 方式 B：零 DOM 流式读取器 `json::reader`（KBoot 鉴权与校验内部使用）
不构建任何中间节点树，粘滞错误状态在末尾通过 `json::finish(r)` 一次性检查：
```k
var r = json::reader(body_bytes);
var scratch: u8[>..] = [];
var amount: i64 = 0;
var email: u8[..127] = "";

json::each_member(r) { key =>
    if key == "amountCents" { amount = json::read_int(r); }
    else if key == "email"  { email = kboot_ddd::clip(json::read_string(r, scratch), 127); }
    else                    { json::skip(r); }
};
if !json::finish(r) { return kboot_ddd::err_validation("json", json::message(r)); }
```

### 方式 C：文档树 `json::parse`（适合动态 Webhook 与测试断言）
```k
var doc: json::Node[>..] = [];
var decoded: u8[>..] = [];
let root, err = json::parse(text, doc, decoded);
guard root else { return; }
let status, ok = json::as_string(json::member(root, "status"));
```

---

## 4. `base64`、`hex`、`csv`、`binary` 与 `regex`

| 模块 | 核心 API | 特点说明 |
| :--- | :--- | :--- |
| **`base64`** | `base64::encode`、`decode`、`encode_url(out, src, padded = false)`、`decode_url` | 全部为 `simd fn`（AVX2/NEON 向量化）；`encode_url` 适配 JWT/JWK（RFC 4648 §5） |
| **`hex`** | `hex::encode(out, src)`、`hex::decode(out, src)` | SIMD 小写编码；解码忽略大小写，失败保持 `out` 不变 |
| **`csv`** | `csv::each_record(text, sep = ',') { fields => ... }`、`csv::format_field(out, s)` | 零拷贝 RFC 4180 流式切片，自动处理引号换行与双写 `""` |
| **`binary`** | 大端/小端整浮编解码（`u16`/`u32`/`u64`/`i64`/`f64`） | 经 SMT 形式化验证的二进制线协议读写工具 |
| **`regex`** | `import regex;` | 基于 SIMD `find_pair` 预过滤（KBoot 入参校验优先使用 128B LUT） |

---

下一篇：**[K 标准库参考 · 异步并发、网络、密码学、TLS 1.3 与 FFI →](async-net-crypto-ffi.md)**
