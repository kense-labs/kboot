# `kboot-mesh`: Zero-Control-Plane Service Discovery, Heartbeats & Typed RPC

> **Package**: `packages/kboot-mesh/kboot_mesh.k` (814 LOC, 100% Pure K)  
> **Role**: Multi-process service registry, TTL heartbeats, Round-Robin failover, and typed JSON RPC with automatic `X-Trace-Id` / `Idempotency-Key` propagation — no Consul, etcd, or Istio required.

## 1. Discovery & RPC API Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `@Service` / `@RpcEndpoint` | Compile-time mesh decorators | Tags services and RPC endpoints |
| `service_register` / `service_heartbeat` / `service_deregister` | `service_register(db, svc, id, host, port, ttl_ms, now_ms) -> DomainError` | Validates hostnames (`mesh_is_valid_host`), maintains lease TTL, deregisters cleanly on shutdown |
| `service_discover_healthy` / `service_pick_round_robin` | `service_pick_round_robin(db, svc, now_ms, rr&, inst&) -> bool` | Filters expired leases and balances across live replicas |
| `rpc_call_raw` / `rpc_post_json<Req, Resp>` | `rpc_post_json(db, svc, path, req, resp&, trace, idem, bearer, cb&, rr&, timeout, status&) -> DomainError` | Combines discovery, Round-Robin failover, `CircuitBreaker`, and trace/idempotency headers |

- Next: [CircuitBreaker & Fencing](kboot-mesh-breaker.html) · [Idempotency-Key & Inbox](kboot-mesh-idempotency.html)
