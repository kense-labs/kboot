# 第 18 章 · 双代际熔断器、64B 令牌桶、幂等键与 `WsHub` FD 围栏

微服务网格与实时通信枢纽位于跨服务最热路径。限流器或事件扇出每多耗 1 微秒都会在万级并发下被放大，而 POSIX 文件描述符整数复用这类内核底层特性更会悄悄制造“误杀无辜用户连接”的线上事故。本章剖析双代际 `CircuitBreaker`、56B `Bulkhead`、单缓存行 64B `TokenBucket`、围栏幂等键/流偏移、`WsHub` `conn_gen` 围栏以及 **`80.13M ops/s`** 的 512 槽环形 `WakeHub`。

---

## 18.1 双代际 `checkfree fn` 熔断器（`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`）

`kboot_mesh::CircuitBreaker`（`packages/kboot-mesh/kboot_mesh.k:219-231`）维护**两个独立单调代际**：
- `closed_epoch`（初始 `1`，每次 `HalfOpen -> Closed` 递增）：拒绝上一轮 `Closed` 代际里迟到的超时回调再次打断刚恢复的链路；
- `half_open_epoch`（初始 `0`，每次 `Open -> HalfOpen` 递增）：拒绝上一轮已超时探针的迟到回调污染新一轮探测。

全部三条核心状态转移函数（`cb_allow_token`、`cb_record_success_impl`、`cb_record_failure_impl`）均为编译器强证的 **`checkfree fn`**，使用防溢出的 `kboot_orm::orm_sat_exp_ms` 计算截止时间，并以 8 字节对齐 CAS 自旋锁保护；配合 `tasks::timeout` 中的 `using` 守卫（`AsyncFanoutTimeout.tla`），取消探针必释放 `half_open_in_flight` 槽位。

---

## 18.2 56B `Bulkhead` 与 64B 单缓存行 `TokenBucket`

- **取消安全 `Bulkhead`（`kboot_mesh.k:2042`，56 字节 = 1 条缓存行）**：`using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms);` 严守 `0 <= in_flight <= max_concurrent`，取消或早退由 `BulkheadPermit.dispose()` 原子归还（`AsyncBulkheadIsolation.tla`）；
- **单缓存行 `TokenBucket`（`kboot_mesh.k:2327-2440`，64 字节 = 8 × `i64`）**：以整数**毫令牌**（`capacity * 1000`）计账；因 `1 token/sec == 1 milli-token/ms`，`tb_refill_locked` 只需 `safe_ms * rate`（**零浮点、零除法**），且 `elapsed_ms` 饱和至 `1,000,000` ms 防溢出（`TokenBucketLimiter.tla`）；加锁 `[+0]` 一次缓存行装填即将全部 8 字带入 L1d；
- **AWS Full-Jitter 退避（`kboot_mesh.k:2442-2460`）**：`kboot_mesh::retry_delay_jitter_ms` 在 `[0, min(max_delay_ms, base_delay_ms * 2^attempt_idx)]` 均匀采样并带防溢出倍增，平滑打散重试惊群。

---

## 18.3 代际围栏 `Idempotency-Key` 与原子 KMQ 流偏移

- **`IdempotencyInbox.tla`**：`kboot_mesh::idempotency_begin_fenced`（`kboot_mesh.k:559`）与 `idempotency_complete_fenced`（`kboot_mesh.k:578`）对同键同体重放缓存响应、同键异体报 `409 Conflict`，并用 `lease_epoch` 防止超时旧进程覆写新请求；
- **`StreamConsumerOffset.tla`**：`kmq_http_produce_async` / `kmq_http_poll_async` 配合 `kboot_mesh::stream_consume_atomic`（`kboot_mesh.k:876`），在**同一 SQL 事务**内落盘业务变更与 `_kboot_stream_offsets`。

---

## 18.4 POSIX 内核 FD 复用物理、`WsHub` `conn_gen` 与 `80.13M ops/s` `WakeHub`

POSIX 标准要求 UNIX 内核（Linux `alloc_fd`、macOS `fdalloc`）每次 `accept()` 优先分配**最小可用非负整数文件描述符**：客户端 A 的 `fd = 17` 断开 2 毫秒后，新连入的客户端 B 极易再次分到 `fd = 17`。后台踢人或广播报错协程若仅按裸整数 `close(17)`，就会**误杀无辜的客户端 B**。

`kboot_realtime::WsHub`（`packages/kboot-realtime/kboot_realtime.k:1045-1297`）在 `ws_hub_subscribe_gen` 时分配 64 位单调 `conn_gen`，`ws_hub_close_client_fenced(hub, sock, conn_gen)` 与 `ws_hub_revoke_tenant_actor` 必须在锁内同时匹配 `(sock, conn_gen)` 才关闭套接字（`WsHubLifecycle.tla`：`NoCrossClientFdClose`、`NoBroadcastToClosedSocket`）。

高频 SSE 广播侧的 `WakeHub` 采用零分配 **512 槽 2 次幂环形缓冲**（`idx = seq & 511`，连续缓存行），实测 **`80.13M ops/s`**（快于 Rust 预分配 512 槽环形缓冲 `59.62M ops/s` 1.34 倍）。

---

下一章：**[第 19 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 5 组反例逐帧取证 →](ch19-tla-methodology-and-counterexamples.md)**
