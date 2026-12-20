# `kboot-mesh`：零外部控制面服务发现、健康心跳与类型安全 RPC

> **所属子包**：`packages/kboot-mesh/kboot_mesh.k`（814 行，100% Pure K）  
> **核心职责**：无需 Consul / etcd / Istio，基于共享数据库提供多进程安全服务注册表、租约心跳摘除、Round-Robin 负载均衡，以及集成 `X-Trace-Id` / `Idempotency-Key` 透传与自动故障转移的类型安全跨服务 JSON RPC 客户端。

## 1. 服务装饰器与服务发现 API 参考

| 类别 | 符号 | 签名 | 说明 |
| :--- | :--- | :--- | :--- |
| **装饰器** | `@Service` / `@RpcEndpoint` | `@Service("ledger", "1.0")` / `@RpcEndpoint("ledger", "POST", "/ledger/post")` | 编译期标注服务契约与 RPC 端点 |
| **建表** | `init_mesh_tables` | `init_mesh_tables(db) -> DomainError` | 初始化 `_kboot_services`、`_kboot_idempotency`、`_kboot_inbox`（`bootstrap_storage` 自动调用） |
| **注册与心跳** | `service_register` | `service_register(db, service_name, instance_id, host, port, ttl_ms, now_ms) -> DomainError` | 注册节点并校验合法主机名（`mesh_is_valid_host`，拒绝 CRLF/NUL 注入） |
| **心跳续租** | `service_heartbeat` | `service_heartbeat(db, service_name, instance_id, ttl_ms, now_ms) -> bool` | 刷新实例租约过期时间；过期节点自动从健康发现结果中剔除 |
| **优雅摘除** | `service_deregister` | `service_deregister(db, service_name, instance_id) -> bool` | 进程优雅停机时主动下线实例，避免最后几毫秒流量打向死节点 |
| **发现与均衡** | `service_discover_healthy` / `service_pick_round_robin` | `service_pick_round_robin(db, service_name, now_ms, rr_cursor&, inst_out&) -> bool` | 查询未过期健康副本并按 Round-Robin 均匀轮询分发 |
| **跨服务 RPC** | `rpc_call_raw` / `rpc_post_json<Req, Resp>` | `rpc_post_json(db, svc, path, req_dto, resp_dto&, trace_id, idem_key, bearer, cb&, rr&, timeout_ms, status&) -> DomainError` | 自动完成：服务发现 -> Round-Robin -> `CircuitBreaker` 熔断 -> 透传 `X-Trace-Id` / `Idempotency-Key` / `Authorization` -> 瞬时故障自动切下一个健康副本重试 |

## 2. 多副本服务注册与类型安全 RPC 示例

```k
// 下游 ledger 实例启动注册（优雅停机时 defer 注销）
let now = kboot_ddd::now_ms();
assert(kboot_mesh::service_register(db, "ledger", "ledger-1", "127.0.0.1", 19100, 10000, now).is_ok());
defer { let _ = kboot_mesh::service_deregister(db, "ledger", "ledger-1"); }

// 上游网关调用 ledger 服务（自动 Round-Robin + 熔断 + 瞬时故障转移）
var cb = CircuitBreaker { failure_threshold: 3, open_cooldown_ms: 5000, .. };
var rr: i64 = 0;
var status: i32 = 0;
var ack = LedgerPostResp { .. };

let err = kboot_mesh::rpc_post_json(
    db, "ledger", "/ledger/post", post_req, ack,
    req.trace_id[..], idem_key, bearer_tok, cb, rr, 3000, status
);
```

- 下一篇：[kboot-mesh · 三态 CircuitBreaker 与半开围栏](kboot-mesh-breaker.html) · [kboot-mesh · 租约围栏 Idempotency-Key 与收件箱](kboot-mesh-idempotency.html)
- 教材配套：[第 9 章 · 微服务网格、熔断幂等与 5 进程集群](../tutorial/ch09-mesh-cluster.html)
