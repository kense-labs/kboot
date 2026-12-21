# 第 18 章 · 双代际熔断器、64B 令牌桶、幂等键与 `WsHub` FD 围栏

微服务网格与实时枢纽跑在全栈最热路径上。限流器或广播扇出每多耗 1 微秒都会在万级并发下放大，而 POSIX 内核最小空闲文件描述符复用这类底层机制更会悄悄断开无辜用户的连接。本章解剖双代际 `CircuitBreaker`、56B `Bulkhead`、单缓存行 64B `TokenBucket`、围栏幂等键/流偏移、`WsHub` `conn_gen` 围栏以及 **`80.13M ops/s`** 的 512 槽环形 `WakeHub`。

---

## 18.1 双代际 `checkfree fn` 熔断器（`CircuitBreaker.tla` & `AsyncFanoutTimeout.tla`）

```
                    failure_count >= failure_threshold
               ┌──────────────────────────────────────────┐
               │                                          ▼
         ┌───────────┐   now >= open_until_ms     ┌─────────────┐
         │ CB_CLOSED │◄───────────────────────────│   CB_OPEN   │
         │(closed_ep)│  half_open_successes>=thr  └─────────────┘
         └───────────┘  (closed_epoch += 1)              ▲
               ▲                                         │ 探针失败或超时
               │        ┌────────────────────────┐       │
               └────────│      CB_HALF_OPEN      │───────┘
                        │ (half_open_epoch += 1) │
                        │   严格限流 1..N 个探针   │
                        └────────────────────────┘
```

`kboot_mesh::CircuitBreaker`（`packages/kboot-mesh/kboot_mesh.k:219-231`）维护两个独立 64 位单调代际：
- **`closed_epoch`**（每次 `HalfOpen -> Closed` 递增）：拦截上一轮 `Closed` 代际迟到的超时回调，防止刚恢复的服务被历史僵尸错误瞬间再次熔断；
- **`half_open_epoch`**（每次 `Open -> HalfOpen` 递增）：拦截上一轮超时探针的迟到回调。

```k
var st: i32 = 0; var ep: i64 = 0;
if !kboot_mesh::cb_allow_token(cb, kboot_ddd::now_ms(), st, ep) {
    return kboot_ddd::err_infra("circuit_open", "upstream circuit breaker is open");
}
// 三条热路径函数均为编译器强证 `checkfree fn`，由 8 字节对齐 CAS 自旋锁保护
let ok = await call_upstream_async(req);
if ok { kboot_mesh::cb_record_success_token(cb, st, ep); }
else  { kboot_mesh::cb_record_failure_token(cb, kboot_ddd::now_ms(), st, ep); }
```

搭配 `tasks::timeout` 中的 `using` 守卫（`AsyncFanoutTimeout.tla`），取消探针必释放 `half_open_in_flight`，彻底消除熔断器卡死在 `CB_HALF_OPEN`。

---

## 18.2 56B `Bulkhead` 与 64B 单缓存行 `TokenBucket`

- **取消安全 `Bulkhead`（`kboot_mesh.k:2042`，56 字节 = 1 条缓存行）**：`using var permit = await kboot_mesh::bulkhead_acquire_async(bh, timeout_ms);` 严守 `0 <= in_flight <= max_concurrent`，取消或早退由 `BulkheadPermit.dispose()` 原子归还（`AsyncBulkheadIsolation.tla`）；
- **单缓存行 `TokenBucket`（`kboot_mesh.k:2327-2440`，64 字节 = 8 × `i64`）**：
  ```k
  // tb_refill_locked（kboot_mesh.k:2363-2376）：零浮点、零除法、零 i64 溢出！
  let elapsed_ms = now_ms - last_ms;
  let safe_ms = if elapsed_ms > 1000000 { 1000000 } else { elapsed_ms }; // 乘法前饱和截断防溢出
  let add_m = safe_ms * rate;                                            // 1 token/s == 1 milli-token/ms！
  let next_m = if cur_m + add_m > cap_m { cap_m } else { cur_m + add_m };
  ```
  抢锁 `[+0]` 一次 64 字节缓存行装填即将全部 8 字带入 L1d（`TokenBucketLimiter.tla`：`TokensWithinBounds`、`ConservationLaw`）；
- **AWS Full-Jitter 退避（`kboot_mesh.k:2442-2460`）**：`kboot_mesh::retry_delay_jitter_ms` 在 `[0, min(max_delay_ms, base_delay_ms * 2^attempt_idx)]` 均匀随机采样（带 `ceil >= cap / 2` 防溢出倍增），打散同步重试惊群。

---

## 18.3 代际围栏 `Idempotency-Key` 与原子 KMQ 流偏移

- **`IdempotencyInbox.tla`**：`kboot_mesh::idempotency_begin_fenced`（`kboot_mesh.k:559`）对同键同体重放缓存状态/响应、同键异体立即报 `409 Conflict`；`idempotency_complete_fenced`（`kboot_mesh.k:578`）核验 `lease_epoch` 防止超时旧请求覆写新结果；
- **`StreamConsumerOffset.tla`**：`kmq_http_produce_async` / `kmq_http_poll_async` 配合 `kboot_mesh::stream_consume_atomic`（`kboot_mesh.k:876`），在**同一 SQL 事务**内落盘业务变更与 `_kboot_stream_offsets`。

---

## 18.4 POSIX 内核 `fdtable` 位图复用物理、`WsHub` `conn_gen` 与 `80.13M ops/s` `WakeHub`

POSIX 强制要求 `accept()` 从进程内核 `fdtable` 位图分配**最小可用非负整数**：

```
内核 open_fds 位图：  [... 15:1 | 16:1 | 17:1 (客户端 A) | 18:1 ...]
  t = 0.0 ms   客户端 A 断开 -> close(17) 将 bit 17 清 0
  t = 2.0 ms   客户端 B 连入 -> accept() 扫描位图，再次将 fd = 17 分配给客户端 B！
  t = 2.5 ms   延迟踢人/广播协程按裸整数调 close(17) -> 误杀无辜客户端 B！
```

`kboot_realtime::WsHub`（`packages/kboot-realtime/kboot_realtime.k:1045-1297`）在 `ws_hub_subscribe_gen` 时为每次订阅分配 64 位单调 `conn_gen`，`ws_hub_close_client_fenced(hub, sock, conn_gen)` 与 `ws_hub_revoke_tenant_actor` 必须在锁内同时匹配 `(sock, conn_gen)` 才关闭套接字（`WsHubLifecycle.tla`：`NoCrossClientFdClose`、`NoBroadcastToClosedSocket`）。

高频 SSE 广播侧的 `WakeHub` 采用零分配 **512 槽 2 次幂环形缓冲**（`idx = seq & 511`，连续缓存行），实测 **`80.13M ops/s`**（快于 Rust 预分配 512 槽环形缓冲 `59.62M ops/s` 1.34 倍）。

---

下一章：**[第 19 章 · Fail-Closed TLA+ / TLC 2.19 方法论与 5 组反例逐帧取证 →](ch19-tla-methodology-and-counterexamples.md)**
