# 性能基准报告：与 Rust 最快全栈 6 维度 31 项实测对比 & 纯 K 体量

本报告包含两套可本地复现的完整实测数据：
1. **KBoot vs Rust 最快全栈 6 维度 31 项正面对比**（可复现源码位于 [benchmarks/rust_compare/src/main.rs](../../benchmarks/rust_compare/src/main.rs.html) 与 [Cargo.toml](../../benchmarks/rust_compare/Cargo.toml.html)）
2. **KBoot v1.0+ 100% 纯 K（0 C/C++ 文件）16 项微基准与三大平台二进制体积**

---

## 1. 测试基线与对比公平性声明

对比对象为**无任何人为设限的 Rust 极致优化构建**（Apple Silicon ARM64，`opt-level = 3`、`lto = "fat"`、`codegen-units = 1`、`panic = "abort"`、`RUSTFLAGS="-C target-cpu=native"`）：
- Web / 异步运行时：`axum 0.8.9` + `tokio 1.54.1`（单进程 4 线程）+ `hyper 1.13.0` + `httparse 1.10.1` + `matchit 0.8.4`
- 密码学与序列化：`ring 0.17.14` + `base64 0.23.1` + `serde_json 1.0.157`
- 存储与数据结构：`rusqlite 0.41.1`（每线程无锁 `thread_local!` SQLite + `WITHOUT ROWID`）+ 自定义 FNV-1a `HashMap` + 预分配零分配 512 槽环形缓冲

---

## 2. 维度 A–C：密码学、解析/路由/JSON 与存储/队列/实时（16/16 全胜）

| 维度 | 基准项 | Rust 最优实现（中位数） | KBoot v0.9.0（中位数） | 领先倍率 |
|---|---|---:|---:|---:|
| **A. 密码学与鉴权** | `pbkdf2_5k`（`ring 0.17` PBKDF2-HMAC-SHA256） | 13.70M iter/s | **26.74M iter/s** | **1.95x** |
| **A. 密码学与鉴权** | `jwt_sign_verify`（`ring + base64` HS256 签发 + 校验） | 3.65M ops/s | **4.39M ops/s** | **1.20x** |
| **A. 密码学与鉴权** | `sha256_64kb`（`ring` ARMv8 汇编 64 KB 流式） | 3,433 MB/s | **3,485 MB/s** | **1.02x** |
| **A. 密码学与鉴权** | `sha256_4kb`（`ring` ARMv8 汇编 4 KB 块） | 3,487 MB/s | **3,505 MB/s** | **1.01x** |
| **B. 解析 / 路由 / JSON** | `json_100_rows`（`rusqlite + serde_json` 100 行直出） | 88.6K qps | **161.9K qps** | **1.83x** |
| **B. 解析 / 路由 / JSON** | `http_req_parse`（`httparse 1.10.1` HTTP/1.1 头解析） | 11.33M ops/s | **18.88M ops/s** | **1.67x** |
| **B. 解析 / 路由 / JSON** | `struct_json_rt`（`serde_json 1.0` vs `fields<T>` 零宏） | 7.82M ops/s | **11.20M ops/s** | **1.43x** |
| **B. 解析 / 路由 / JSON** | `match_route_param`（`matchit 0.8.4` 多参数路由） | 44.81M ops/s | **54.32M ops/s** | **1.21x** |
| **B. 解析 / 路由 / JSON** | `validate_struct`（手写 Rust vs 128B LUT + `const for`） | 80.52M ops/s | **95.24M ops/s** | **1.18x** |
| **B. 解析 / 路由 / JSON** | `match_route_20_table`（`matchit 0.8.4` 20 路由分发表） | 52.52M ops/s | **58.55M ops/s** | **1.11x** |
| **C. 存储 / 队列 / 实时** | `metrics_inc_64`（FNV-1a `HashMap` vs 开放寻址指标表） | 101.26M ops/s | **203.25M ops/s** | **2.01x** |
| **C. 存储 / 队列 / 实时** | `sqlite_select_json`（`rusqlite + serde_json` 单行查询） | 3.46M qps | **5.05M qps** | **1.46x** |
| **C. 存储 / 队列 / 实时** | `wakehub_publish`（零分配 512 槽环形缓冲） | 59.62M ops/s | **80.13M ops/s** | **1.34x** |
| **C. 存储 / 队列 / 实时** | `cache_put_get`（`WITHOUT ROWID` TTL 缓存） | 1.51M ops/s | **1.81M ops/s** | **1.20x** |
| **C. 存储 / 队列 / 实时** | `dist_lock_cycle`（租约围栏分布式锁周期） | 858.5K ops/s | **998.4K ops/s** | **1.16x** |
| **C. 存储 / 队列 / 实时** | `queue_enqueue_claim_ack`（持久化入队 + 认领 + ACK） | 136.8K ops/s | **157.9K ops/s** | **1.15x** |

---

## 3. 维度 D：真实 HTTP/1.1 Keep-Alive、Pipelining 与全栈压测（10/10 全胜）

全部场景均为同机 1 进程（1T vs 1T / 4T vs 4T）、`0` 错误率，同时比较吞吐量（RPS）与 P50/P99 尾延迟：

| 压测场景 | Rust `axum 0.8 + tokio 1.54`（P50 / P99） | KBoot `kqueue/epoll`（P50 / P99） | 领先倍率 |
|---|---:|---:|---:|
| `GET /ping`（4T, 32c, **pipeline=8**） | 622,392 rps (404 / 556 µs) | **1,007,024 rps (246 / 377 µs)** | **1.62x** |
| `GET /ping`（4T, 32 conns） | 77,855 rps (316 / 1,893 µs) | **101,654 rps (300 / 742 µs)** | **1.31x** |
| `GET /db/items/42`（1T, 16 conns, med-5） | 100,900 rps (145 / 333 µs) | **117,775 rps (127 / 314 µs)** | **1.17x** |
| `GET /db/items`（4T, **100 行 JSON**） | 122,202 rps (259 / 413 µs) | **133,274 rps (235 / 357 µs)** | **1.09x** |
| `POST /api/orders`（4T, **JWT + JSON + 校验 + SQLite**） | 136,200 rps (229 / 363 µs) | **142,197 rps (219 / 329 µs)** | **1.04x** |
| `GET /db/items/42`（4T, 32 conns） | 135,060 rps (229 / 385 µs) | **141,117 rps (221 / 334 µs)** | **1.04x** |
| `GET /ping`（4T, **128 conns**） | 109,579 rps (1,148 / 1,498 µs) | **113,041 rps (1,123 / 1,441 µs)** | **1.03x** |
| `GET /ping`（1T, 16 conns, med-5） | 113,829 rps (131 / 284 µs) | **116,513 rps (130 / 281 µs)** | **1.02x** |
| `GET /db/items/42`（4T, **`kqueue` 64c DB**） | 158,542 rps (395 / 574 µs) | **160,316 rps (390 / 567 µs)** | **1.01x** |
| `GET /ping`（4T, **`kqueue` 256c**） | 161,212 rps (1,568 / 1,911 µs) | **161,402 rps (1,567 / 1,885 µs)** | **1.00x+** |

---

## 4. 维度 E：系统资源体量、高并发内存与编译速度（5/5 全胜）

| 工程指标 | Rust (`lto="fat"`, `codegen-units=1`) | KBoot (`-O3 --lto --cpu=native`) | KBoot 优势 |
|---|---:|---:|---:|
| Release `-O3 --lto` 应用重编耗时（med-3） | 5.17 s | **1.19 s** | **4.34x 更快** |
| 4 线程高并发负载内存（64c DB + 256c） | 15.22 MB RSS / 13.90 MB phys | **3.97 MB RSS / 3.63 MB phys** | **3.83x 更省内存** |
| Strip 后单二进制体积（`strip -x`） | 898.6 KB | **237.0 KB** | **3.79x 更小** |
| 单线程 DB 负载内存（16 conns） | 4.19 MB RSS / 2.88 MB phys | **2.70 MB RSS / 2.03 MB phys** | **1.55x 更省内存** |
| 冷启动至首个 `200 OK`（med-11） | 5.98 ms | **5.64 ms** | **1.06x 更快** |

---

## 5. KBoot v1.0+ 100% 纯 K 架构（0 C/C++ 文件）微基准与跨平台体量

自 v1.0 起，KBoot 将 `packages/` 下全部代码迁移为 **100% 纯 K**（由 `make pure-k-check` 强制校验 0 个 `.c`/`.h`/`.cpp` 文件），彻底消除 C 工具链与跨平台胶水维护成本：

| 子系统 | 纯 K 基准项 | 纯 K 吞吐量 |
|---|---|---:|
| **密码学与认证** | `sha256_64kb` / `pbkdf2_5k` / `jwt_sign_verify` | **436.7 MB/s** · **3.92M iter/s** · **766.6K ops/s** |
| **解析 / 路由 / JSON** | `match_route_20_table` / `validate_struct` / `struct_json_rt` / `http_req_parse` | **80.13M/s** · **32.11M/s** · **11.38M/s** · **7.43M/s** |
| **存储 / 队列 / 实时** | `metrics_inc_64` / `wakehub_publish` / `sqlite_select_json` / `queue_enqueue_claim_ack` | **202.02M/s** · **78.74M/s** · **4.08M qps** · **210.2K/s** |

| 目标平台 | 架构 | 构建命令 | Strip 后体积 |
|---|---|---|---:|
| **macOS** | ARM64 (Apple Silicon) | `k build -O3 --lto --cpu=native` | **~240 KB** |
| **Linux** | ARM64 (Ubuntu) | `k build -O3 --lto --cpu=native` | **~285 KB** |
| **Windows 11** | x86_64 | `k build -O3` | **~484 KB** |

## 6. 一键本地复现命令

```bash
# 1. 运行 KBoot 原生 AOT 基准套件
make bench

# 2. 编译并运行同机 Rust (Axum + Tokio + Ring + Matchit + Rusqlite) 对比基准
cd benchmarks/rust_compare && RUSTFLAGS="-C target-cpu=native" cargo build --release
./target/release/rust_compare
```
