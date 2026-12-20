# Performance Benchmarks: 31/31 Head-to-Head vs Rust's Fastest Stack & Pure-K Footprint

This report publishes two reproducible benchmark suites hosted directly inside this repository:
1. **6-Dimension, 31-Metric Head-to-Head vs Ultra-Optimized Rust** ([benchmarks/rust_compare/src/main.rs](../benchmarks/rust_compare/src/main.rs.html) & [Cargo.toml](../benchmarks/rust_compare/Cargo.toml.html))
2. **KBoot v1.0+ 100% Pure-K (0 C/C++ files) 16-Workload Suite & Cross-Platform Footprint**

---

## 1. Unhandicapped Rust Baseline Specification

Compared on Apple Silicon ARM64 against an unhandicapped Rust release build (`opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`, `RUSTFLAGS="-C target-cpu=native"`):
- **HTTP & Routing**: `axum 0.8.9`, `tokio 1.54.1` (4-thread runtime), `hyper 1.13.0`, `httparse 1.10.1`, `matchit 0.8.4`
- **Crypto & JSON**: `ring 0.17.14`, `base64 0.23.1`, `serde_json 1.0.157`
- **Storage & Telemetry**: `rusqlite 0.41.1` (zero-mutex `thread_local!` SQLite + `WITHOUT ROWID`), custom FNV-1a `HashMap`, pre-allocated 512-slot ring buffer

---

## 2. Dimensions A–C: Crypto, Parsing/Routing/JSON & Storage/Queue/Realtime (16/16 Wins)

| Dimension | Benchmark | Ultra-Optimized Rust (median) | KBoot v0.9.0 (median) | Speedup |
|---|---|---:|---:|---:|
| **A. Crypto & Auth** | `pbkdf2_5k` (`ring 0.17` PBKDF2-HMAC-SHA256) | 13.70M iter/s | **26.74M iter/s** | **1.95x** |
| **A. Crypto & Auth** | `jwt_sign_verify` (`ring + base64` HS256 sign + verify) | 3.65M ops/s | **4.39M ops/s** | **1.20x** |
| **A. Crypto & Auth** | `sha256_64kb` (`ring` ARMv8 asm 64 KB streaming) | 3,433 MB/s | **3,485 MB/s** | **1.02x** |
| **A. Crypto & Auth** | `sha256_4kb` (`ring` ARMv8 asm 4 KB block) | 3,487 MB/s | **3,505 MB/s** | **1.01x** |
| **B. Parse/Route/JSON** | `json_100_rows` (`rusqlite + serde_json` 100-row stream) | 88.6K qps | **161.9K qps** | **1.83x** |
| **B. Parse/Route/JSON** | `http_req_parse` (`httparse 1.10.1` HTTP/1.1 parse) | 11.33M ops/s | **18.88M ops/s** | **1.67x** |
| **B. Parse/Route/JSON** | `struct_json_rt` (`serde_json` vs `fields<T>` codec) | 7.82M ops/s | **11.20M ops/s** | **1.43x** |
| **B. Parse/Route/JSON** | `match_route_param` (`matchit 0.8.4` multi-param route) | 44.81M ops/s | **54.32M ops/s** | **1.21x** |
| **B. Parse/Route/JSON** | `validate_struct` (hand-tuned Rust vs 128B LUT) | 80.52M ops/s | **95.24M ops/s** | **1.18x** |
| **B. Parse/Route/JSON** | `match_route_20_table` (`matchit 0.8.4` 20-route API) | 52.52M ops/s | **58.55M ops/s** | **1.11x** |
| **C. Storage/Queue/RT** | `metrics_inc_64` (FNV-1a `HashMap` vs open-addressed) | 101.26M ops/s | **203.25M ops/s** | **2.01x** |
| **C. Storage/Queue/RT** | `sqlite_select_json` (`rusqlite + serde_json`) | 3.46M qps | **5.05M qps** | **1.46x** |
| **C. Storage/Queue/RT** | `wakehub_publish` (zero-alloc 512-slot ring) | 59.62M ops/s | **80.13M ops/s** | **1.34x** |
| **C. Storage/Queue/RT** | `cache_put_get` (`WITHOUT ROWID` TTL cache) | 1.51M ops/s | **1.81M ops/s** | **1.20x** |
| **C. Storage/Queue/RT** | `dist_lock_cycle` (lease-fenced DistributedLock) | 858.5K ops/s | **998.4K ops/s** | **1.16x** |
| **C. Storage/Queue/RT** | `queue_enqueue_claim_ack` (durable claim + fenced ACK) | 136.8K ops/s | **157.9K ops/s** | **1.15x** |

---

## 3. Dimension D: Live HTTP/1.1 Keep-Alive, Pipelining & Full-Stack Auth+DB (10/10 Wins)

| Scenario | Rust `axum 0.8 + tokio 1.54` (P50 / P99) | KBoot `kqueue/epoll` (P50 / P99) | Speedup |
|---|---:|---:|---:|
| `GET /ping` (4T, 32c, **pipeline=8**) | 622,392 rps (404 / 556 µs) | **1,007,024 rps (246 / 377 µs)** | **1.62x** |
| `GET /ping` (4T, 32 conns) | 77,855 rps (316 / 1,893 µs) | **101,654 rps (300 / 742 µs)** | **1.31x** |
| `GET /db/items/42` (1T, 16 conns, med-5) | 100,900 rps (145 / 333 µs) | **117,775 rps (127 / 314 µs)** | **1.17x** |
| `GET /db/items` (4T, **100-row JSON**) | 122,202 rps (259 / 413 µs) | **133,274 rps (235 / 357 µs)** | **1.09x** |
| `POST /api/orders` (4T, **JWT + JSON + Validate + SQLite**) | 136,200 rps (229 / 363 µs) | **142,197 rps (219 / 329 µs)** | **1.04x** |
| `GET /db/items/42` (4T, 32 conns) | 135,060 rps (229 / 385 µs) | **141,117 rps (221 / 334 µs)** | **1.04x** |
| `GET /ping` (4T, **128 conns**) | 109,579 rps (1,148 / 1,498 µs) | **113,041 rps (1,123 / 1,441 µs)** | **1.03x** |
| `GET /ping` (1T, 16 conns, med-5) | 113,829 rps (131 / 284 µs) | **116,513 rps (130 / 281 µs)** | **1.02x** |
| `GET /db/items/42` (4T, **`kqueue` 64c DB**) | 158,542 rps (395 / 574 µs) | **160,316 rps (390 / 567 µs)** | **1.01x** |
| `GET /ping` (4T, **`kqueue` 256c**) | 161,212 rps (1,568 / 1,911 µs) | **161,402 rps (1,567 / 1,885 µs)** | **1.00x+** |

---

## 4. Dimension E: Systems Footprint & Developer Velocity (5/5 Wins)

| Metric | Rust (`lto="fat"`, `codegen-units=1`) | KBoot (`-O3 --lto --cpu=native`) | Advantage |
|---|---:|---:|---:|
| Release `-O3 --lto` rebuild time (med-3) | 5.17 s | **1.19 s** | **4.34x faster** |
| 4T memory under load (64c DB + 256c) | 15.22 MB RSS / 13.90 MB phys | **3.97 MB RSS / 3.63 MB phys** | **3.83x lower RSS** |
| Stripped binary size (`strip -x`) | 898.6 KB | **237.0 KB** | **3.79x smaller** |
| 1T DB memory under load (16 conns) | 4.19 MB RSS / 2.88 MB phys | **2.70 MB RSS / 2.03 MB phys** | **1.55x lower RSS** |
| Cold startup to first `200 OK` (med-11) | 5.98 ms | **5.64 ms** | **1.06x faster** |

---

## 5. KBoot v1.0+ 100% Pure-K Architecture (0 C/C++ Files) & Cross-Platform Footprint

Starting in v1.0, KBoot migrated every subpackage under `packages/` to **100% Pure K** (enforced by `make pure-k-check`), removing all C/C++ wrapper dependencies while preserving sub-500 KB stripped binaries across macOS (`~240 KB`), Linux ARM64 (`~285 KB`), and Windows x86_64 (`~484 KB`).

```bash
# Reproduce KBoot benchmarks & Rust comparison locally:
make bench
cd benchmarks/rust_compare && RUSTFLAGS="-C target-cpu=native" cargo build --release && ./target/release/rust_compare
```
