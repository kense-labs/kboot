# `kboot-mesh`：租约围栏 `Idempotency-Key`、事件收件箱与签名 Webhook 中继

> **源码位置**：`packages/kboot-mesh/kboot_mesh.k`（L410–L649, L756–L814）  
> **形式化验证**：`specs/tla/IdempotencyInbox.tla`（SingleExecutionPerKey · StaleLeaseFenced · ExactlyOnceInboxAccept）  
> **核心职责**：为跨进程写接口提供严格防重放/防双扣的 `Idempotency-Key` 存储，以及面向跨服务事件消费的 HMAC-SHA256 验签、收件箱去重与 Outbox Webhook 中继器。

## 1. `Idempotency-Key` 三态决策常量与租约围栏协议

| 常量 | 整数值 | 含义与服务端动作 |
| :--- | :---: | :--- |
| `kboot_mesh::IDEM_IN_PROGRESS` | `0` | 另一个并发请求正持有该键的活跃租约 -> 返回 `409 Conflict` 提示稍后重试 |
| `kboot_mesh::IDEM_ACQUIRED` | `1` | 当前调用者原子赢得所有权并获得 `lease_epoch` -> 执行业务，随后用 `idempotency_complete_fenced` 保存结果（失败则用 `idempotency_abort_fenced` 释放） |
| `kboot_mesh::IDEM_REPLAY` | `2` | 该键此前已成功完成 -> 直接回放 `cached_status` 与 `cached_body`，零业务副作用！ |
| *(请求体哈希不一致)* | 返回 `err_conflict` | 同一 `scope_key` 携带不同 `request_hash` -> 立即返回 `409 Conflict` 阻止重放篡改！ |

## 2. 完整 API 参考

| 类别 | 函数 | 签名 | 说明 |
| :--- | :--- | :--- | :--- |
| **幂等开始** | `idempotency_begin_fenced` | `idempotency_begin_fenced(db, scope_key, req_hash, now_ms, lease_ttl_ms, lease_epoch&, status&, body&) -> i32, DomainError` | **推荐生产用法**：原子抢占/回收过期崩溃租约并颁发单调递增 `lease_epoch` |
| **幂等提交** | `idempotency_complete_fenced` | `idempotency_complete_fenced(db, scope_key, lease_epoch, http_status, resp_body, now_ms) -> bool, DomainError` | 仅当 `lease_epoch` 仍匹配时落库响应；过期慢节点返回 `false` 杜绝覆盖新结果 |
| **幂等中止** | `idempotency_abort_fenced` | `idempotency_abort_fenced(db, scope_key, lease_epoch) -> bool` | 业务异常未执行成功时按围栏删除进行中记录，允许客户端立即重试 |
| **消费收件箱** | `mesh_inbox_accept` | `mesh_inbox_accept(db, event_id, event_type, source_service, payload_json, now_ms) -> bool, DomainError` | 基于 `_kboot_inbox(event_id)` 主键去重：首次到达返回 `true`，重复投递返回 `false` |
| **Webhook 签名** | `webhook_sign` / `webhook_verify` | `webhook_verify(event_id, payload_json, sig_hex, secret) -> bool` | HMAC-SHA256 对 `event_id + "." + payload_json` 签名，常量时间 `ct_eq` 验签防伪造 |
| **Outbox 中继** | `mesh_relay_outbox_once` | `mesh_relay_outbox_once(db, target_svc, webhook_path, secret, cb&, rr&, now_ms, lease_ms, max_attempts) -> i32, DomainError` | 一步串联：认领 `_kboot_outbox` -> HMAC 签名 -> 经服务发现与 `CircuitBreaker` POST 到下游 -> 标记 published 或退避重试 |

## 3. 生产网关幂等守卫完整模板

```k
var lease_epoch: i64 = 0;
var cached_status: i32 = 0;
var cached_body: u8[>..] = [];
let dec, ierr = kboot_mesh::idempotency_begin_fenced(
    db, scope_key, req_hash, kboot_ddd::now_ms(), 15000, lease_epoch, cached_status, cached_body
);
if !ierr.is_ok() { let _ = resp.error(ierr); return; } // 负载哈希冲突 -> 409
if dec == kboot_mesh::IDEM_REPLAY { let _ = resp.json(cached_status, cached_body[..]); return; }
if dec == kboot_mesh::IDEM_IN_PROGRESS {
    let _ = resp.error(kboot_ddd::err_conflict("in_progress", "duplicate request in flight"));
    return;
}

// 赢得所有权 -> 执行下游扣款并带 lease_epoch 围栏提交
let ok, body = do_transfer(db, req);
if !ok {
    let _ = kboot_mesh::idempotency_abort_fenced(db, scope_key, lease_epoch);
    let _ = resp.error(kboot_ddd::err_infra("transfer_failed", "upstream error"));
    return;
}
let _, cerr = kboot_mesh::idempotency_complete_fenced(db, scope_key, lease_epoch, 201, body[..], kboot_ddd::now_ms());
if !cerr.is_ok() { let _ = resp.error(cerr); return; }
let _ = resp.json(201, body[..]);
```

- 上一篇：[kboot-mesh · 三态 CircuitBreaker 与半开围栏](kboot-mesh-breaker.html)
- 实战压测：[tests/kpm_cluster/gateway_svc.k](../../../tests/kpm_cluster/gateway_svc.k.html)
