# `kboot-mesh`：三态熔断器（`CircuitBreaker`）与半开探索围栏

> **源码位置**：`packages/kboot-mesh/kboot_mesh.k`（L218–L409）  
> **形式化验证**：`specs/tla/CircuitBreaker.tla`（HalfOpenProbeCap · StaleOutcomeFenced · CleanRecovery）  
> **核心职责**：防止上游下游级联雪崩的并发安全三态熔断器，通过单调 `epoch` 围栏令牌彻底根除“旧时期慢失败误杀半开恢复探针”的经典并发 Bug。

## 1. 状态转换图与 `epoch` 围栏机制

```
                连续失败 >= failure_threshold
   [Closed (0)] -----------------------------> [Open (1)]
        ^                                          |
        | HalfOpen 探针成功                         | 经过 open_cooldown_ms
        |                                          v
        +------------------------------------ [HalfOpen (2)]
                HalfOpen 探针失败 -> 重新 Open（单探针上限，防惊群！）
```

**为什么必须带 `(admitted_state, admitted_epoch)` 围栏？**
设想请求 A 在 `Closed (epoch=1)` 时发出并阻塞了 8 秒；期间服务熔断进入 `Open (epoch=2)`，5 秒后冷却到期进入 `HalfOpen (epoch=3)` 并放行了健康探针 B。如果此时迟到的请求 A 超时返回失败，普通熔断器会把正在恢复的 `HalfOpen` 直接打回 `Open`！KBoot 的 `cb_allow_token` 颁发 `(admitted_state, admitted_epoch)` 令牌，迟到回报因 `admitted_epoch != cb.epoch` 被**安全丢弃**。

## 2. 完整 `CircuitBreaker` API 参考

| 函数 / 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `cb.call(now_ms) { ... }` | `call<Body>(cb&, now_ms) -> DomainError` | **最推荐用法**：自动申请围栏令牌、执行尾随块并按结果调用 `cb_record_success_token` / `cb_record_failure_token`；熔断开启时直接返回 `err_infra("circuit_open", ...)` |
| `cb_allow_token` | `cb_allow_token(cb&, now_ms, state_out&, epoch_out&) -> bool` | 并发加锁申请放行令牌；`HalfOpen` 状态下严格限制在途探针数（防惊群打垮刚恢复的服务） |
| `cb_record_success_token` | `cb_record_success_token(cb&, admitted_state, admitted_epoch)` | 带令牌上报成功；`HalfOpen` 匹配令牌成功即重置回 `Closed` |
| `cb_record_failure_token` | `cb_record_failure_token(cb&, now_ms, admitted_state, admitted_epoch)` | 带令牌上报失败；过期 `epoch` 回报自动忽略 |
| `cb_allow` / `cb_record_success` / `cb_record_failure` | 非围栏快捷方法 | 适合单线程测试场景 |
| `is_retryable_status` / `is_circuit_failure_status` | `is_circuit_failure_status(status) -> bool` | 区分 5xx/网络故障（计入熔断）与 4xx 业务参数错（不触发熔断！） |

## 3. 代码配方与单元测试

```k
var cb = CircuitBreaker {
    failure_threshold: 2,
    open_cooldown_ms: 5000,
    ..
};

// 1. 两次下游 503 故障触发熔断
let e1 = cb.call(1000) { kboot_ddd::err_infra("upstream", "503") };
let e2 = cb.call(1100) { kboot_ddd::err_infra("upstream", "503") };
assert(!e1.is_ok() && !e2.is_ok());

// 2. 冷却期内快速失败（不会触碰下游）
var st: i32 = 0; var ep: i64 = 0;
assert(!kboot_mesh::cb_allow_token(cb, 3000, st, ep));

// 3. 冷却期满放行 1 个半开探针，成功后恢复 Closed
assert(kboot_mesh::cb_allow_token(cb, 7000, st, ep));
kboot_mesh::cb_record_success_token(cb, st, ep);
assert(kboot_mesh::cb_allow_token(cb, 7100, st, ep));
```

## 4. 取消安全异步舱壁（`Bulkhead`）、弹性追踪 RPC 与异步 OTLP / 多算法 JWKS

经 `specs/tla/AsyncBulkheadIsolation.tla` 形式化验证（`BoundedInFlight`、`ExactPermitConservation`、`ExactWaiterConservation`、`NeverFreedWhileInUse`）：

- **异步舱壁限流（`using`/`dispose()`）**：`using var bh = kboot_mesh::bulkhead_open(16);` 搭配 `using var permit = await kboot_mesh::bulkhead_acquire_async(bh, 200);`，即使在 `tasks::timeout` 等待中途被取消，也由 `defer` 精确归还等待者与并发许可，零泄漏。
- **全链路弹性异步 RPC**：`mesh_call_with_traceparent(call, tc)` + `await mesh_call_resilient_async(call, bh, cb, now_ms, 200, 3, 10)` 一站式组合舱壁限流、W3C `traceparent` 透传、取消安全熔断器与指数退避重试。
- **异步 OTLP 导出与多算法远程 JWKS**：`otlp_make_export_call` + `await otlp_export_call_async` 异步推送 `OtlpBatcher` 批次；`jwks_remote_apply_json` + `jwks_remote_verify_multi` 支持 `ES256` 与 `EdDSA` 双算法并保留粘性吊销墓碑。
- **取消安全原子令牌桶（`TokenBucket`）与全抖动指数退避（`RetryPolicy`）**：`using var tb = token_bucket_open(capacity, refill_per_sec);` + `token_bucket_try_take` / `await token_bucket_acquire_async`（经 `specs/tla/TokenBucketLimiter.tla` 证明严格令牌守恒与单调时钟），搭配 `retry_delay_jitter_ms` 避免重试惊群。

- 上一篇：[kboot-mesh · 服务发现与类型安全 RPC](kboot-mesh.html)
- 下一篇：[kboot-mesh · 租约围栏 Idempotency-Key、收件箱与 Webhook 中继](kboot-mesh-idempotency.html)
