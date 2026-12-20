# 第 9 章：微服务网格、三态熔断器、幂等围栏与 5 进程热重载集群

> 本章目标：当单体需要拆分为多服务/多副本集群时，用 `kboot-mesh` + `kboot-cli` 零外部控制面落地生产级微服务——涵盖服务注册心跳与 Round-Robin 故障转移、带半开探索围栏的三态 `CircuitBreaker`（`CircuitBreaker.tla`）、带租约围栏的 `Idempotency-Key` 与事件收件箱（`IdempotencyInbox.tla`）、HMAC-SHA256 签名 Webhook 中继，以及 `kboot.dev.kcl` 本地 5 进程热重载编排。

## 9.1 零外部控制面的服务发现与 Round-Robin 故障转移

`kboot-mesh` 基于共享数据库中的 `_kboot_services` 表实现去中心化服务发现与健康心跳，无需部署 Consul / etcd / Istio：

```k
// 1. 下游账本服务启动时注册实例，并周期续约心跳（TTL = 10s）
let now = kboot_ddd::now_ms();
assert(kboot_mesh::service_register(db, "ledger", "ledger-1", "127.0.0.1", 19100, 10000, now).is_ok());
let _ = kboot_mesh::service_heartbeat(db, "ledger", "ledger-1", 10000, now + 3000);

// 2. 上游网关按 Round-Robin 自动跳过心跳超时的故障实例
var rr_cursor: i64 = 0;
var inst = ServiceInstance { .. };
if kboot_mesh::service_pick_round_robin(db, "ledger", kboot_ddd::now_ms(), rr_cursor, inst) {
    // 路由到 inst.host : inst.port
}
```

## 9.2 三态 `CircuitBreaker` 与半开探测围栏（`CircuitBreaker.tla`）

上游依赖宕机时，如果网关继续盲目重试，会引发全链路雪崩。`kboot-mesh` 的 `CircuitBreaker` 维护三个状态（`Closed(0)` -> `Open(1)` -> `HalfOpen(2)`），并且为每次放行颁发 `(admitted_state, admitted_epoch)` 围栏令牌：
- 连续失败达到 `failure_threshold` -> 立即熔断进入 `Open`，在 `open_cooldown_ms` 内快速失败返回 `503`/`err_infra`。
- 冷却期过后 -> 仅放行 **1 个** 半开探针请求（`HalfOpen`），其余并发流量依然快速拒绝。
- 若旧 `Closed` 时代发出的迟到失败回报在 `HalfOpen` 阶段才到达，围栏令牌校验 `admitted_epoch != cb.epoch` 会**直接丢弃陈旧回报**，防止误杀正在恢复的探针（已由 `specs/tla/CircuitBreaker.tla` 验证）。

```k
var ledger_cb = CircuitBreaker {
    failure_threshold: 3,
    open_cooldown_ms: 5000,
    ..
};

// 方式 A：尾随代码块自动处理 allow + success/failure 记录
let err = ledger_cb.call(kboot_ddd::now_ms()) {
    call_remote_ledger(db, payload)
};

// 方式 B：配合 rpc_post_json 自动集成服务发现 + 重试 + 熔断 + Trace/Idempotency 头透传
var resp_dto = LedgerAck { .. };
var status: i32 = 0;
let rpc_err = kboot_mesh::rpc_post_json(
    db, "ledger", "/ledger/post", req_dto, resp_dto,
    req.trace_id[..], idem_key, bearer_tok, ledger_cb, rr_cursor, 3000, status
);
```

## 9.3 租约围栏 `Idempotency-Key` 与事件收件箱去重（`IdempotencyInbox.tla`）

网络超时重试是分布式系统的常态。如果客户端在收到 `POST /v1/payouts` 响应前断网重发，后端必须保证**绝不重复入账**，且返回与首次完全一致的响应体：

```k
let now = kboot_ddd::now_ms();
var lease_epoch: i64 = 0;
var cached_status: i32 = 0;
var cached_body: u8[>..] = [];

let decision, ierr = kboot_mesh::idempotency_begin_fenced(
    db, scope_key, req_hash, now, 15000, lease_epoch, cached_status, cached_body
);
// 同一个 Idempotency-Key 携带不同请求体（req_hash 不一致）会在此直接返回 409 Conflict DomainError
if !ierr.is_ok() { let _ = resp.error(ierr); return; }

if decision == kboot_mesh::IDEM_REPLAY {
    // 已完成：直接回放缓存响应，零副作用！
    let _ = resp.json(cached_status, cached_body[..]);
    return;
}
if decision == kboot_mesh::IDEM_IN_PROGRESS {
    // 另一个请求正在处理中：返回 409 Conflict 提示稍后重试
    let _ = resp.error(kboot_ddd::err_conflict("idempotency_in_progress", "request in progress"));
    return;
}

// decision == kboot_mesh::IDEM_ACQUIRED：执行业务，并用 lease_epoch 围栏提交或中止
let body = execute_payout(db, req);
let _, cerr = kboot_mesh::idempotency_complete_fenced(db, scope_key, lease_epoch, 201, body[..], kboot_ddd::now_ms());
if !cerr.is_ok() {
    let _ = kboot_mesh::idempotency_abort_fenced(db, scope_key, lease_epoch);
    let _ = resp.error(cerr);
    return;
}
let _ = resp.json(201, body[..]);
```

下游接收跨服务 Outbox Webhook 时，两行代码即可同时完成 HMAC-SHA256 防伪造验签 + 收件箱去重：

```k
if !kboot_mesh::webhook_verify(event_id, req.body[..], sig_hex, webhook_secret) {
    let _ = resp.error(kboot_ddd::err_unauthorized("invalid webhook signature"));
    return;
}
let accepted, err = kboot_mesh::mesh_inbox_accept(db, event_id, event_type, "billing", req.body[..], kboot_ddd::now_ms());
if !accepted {
    let _ = resp.json(200, "{\"duplicate\":true}"); // 幂等吞掉重复投递
    return;
}
```

## 9.4 用 `kboot.dev.kcl` 一键编排 5 进程本地开发与压测集群

在项目根目录创建声明式拓扑文件 `kboot.dev.kcl`，即可通过 `./build/kboot dev` 自动并行编译、托管 `kpm` 多进程、分配连续端口、内置 Round-Robin 反向代理，并在源码改动时增量重编译 + 平滑滚动重启：

```kcl
# tests/kpm_cluster/kboot.dev.kcl — 3×ledger + 2×gateway 真实 5 进程集群
service "ledger" {
    entry = "ledger_svc.k"
    port = 19100
    workers = 3
    prefix = "/ledger"
    env = {
        DB_PATH = "/tmp/kpm_mesh.db"
    }
}

service "gateway" {
    entry = "gateway_svc.k"
    port = 19200
    workers = 2
    prefix = "/v1"
    env = {
        DB_PATH = "/tmp/kpm_mesh.db"
        UPSTREAM = "ledger"
        IDEM_TTL_MS = "15000"
    }
}
```

常用集群管理命令：

```bash
# 启动全集群 + 内置 Round-Robin 代理并流式查看日志
./build/kboot dev --dir tests/kpm_cluster --proxy 19300 --proxy-service gateway --logs

# 查看全部工作进程健康状态（支持 --json）
./build/kboot dev:status --dir tests/kpm_cluster

# 追踪指定服务日志 / 重启 / 停止集群
./build/kboot dev:logs --dir tests/kpm_cluster ledger -f
./build/kboot dev:restart --dir tests/kpm_cluster gateway
./build/kboot dev:stop --dir tests/kpm_cluster
```

## 9.5 结业验收：跑通全套 5 进程混沌竞态风暴与 TLA+ 验证

```bash
# 1. 运行 13 子包单元测试 + 4 个独立实战项目测试 + 多线程原生 E2E
make pure-k-check && make test && make test-examples && make test-e2e

# 2. 运行 5 进程真实操作系统集群 6 场并发竞态风暴压测
make test-kpm-race

# 3. 运行全部 9 套 TLA+ / TLC 形式化验证
make verify
```

恭喜你完成了 KBoot 从零基础到 5 进程微服务集群的完整实战教材！下一步建议直接深入任意子模块的专题手册，或用 `./build/kboot new` 启动你的第一个纯 K 生产项目。

- 上一章：[第 8 章 · 记忆化工作流与 Saga 补偿](ch08-workflows-saga.html)
- 返回大纲：[KBoot 实战教材总览](../tutorial.html)
- 延伸参考：[kboot-mesh 服务发现](../packages/kboot-mesh.html) · [kboot-mesh 三态熔断器](../packages/kboot-mesh-breaker.html) · [kboot-mesh 幂等与收件箱](../packages/kboot-mesh-idempotency.html) · [kboot-cli 多进程编排](../packages/kboot-cli-dev.html)
