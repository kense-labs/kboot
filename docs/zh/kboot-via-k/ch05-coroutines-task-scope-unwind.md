# 第 5 章 · 无栈协程、`task_scope()` 与 `using`/`dispose()` 取消展开

为什么 KBoot 将全部主装饰器（`@Get`、`@Post`、`@Job`、`@WorkflowDef`、`@CommandHandler`）默认设计为 `async fn`，而把同步接口明确归为 `*Sync`（`@GetSync`、`@JobSync`）逃生口？答案根植于**内核抢占式线程上下文切换**与**编译器无栈协程状态机**的硬件代价差距。

---

## 5.1 OS 线程上下文切换 vs 无栈协程状态机

以承载 10,000 条空闲 Keep-Alive HTTP / WebSocket 长连接为例：

| 硬件维度 | 每连接一 OS 线程 | KBoot `async fn` + `task_scope()` |
| :--- | :--- | :--- |
| **虚拟/物理栈内存** | 每线程 8 MiB 虚拟栈 / 16–64 KiB 物理页（1 万连接需 160–640 MB） | 仅保留跨越 `await` 的存活局部变量（活跃请求仅 ~4–8 KB） |
| **切换机制** | 陷入内核 -> 保存全部通用寄存器 + SIMD/FPU + 调度队列 -> 恢复 | 用户态 `switch (frame->state)` 跳转（~10–20 ns，零系统调用） |
| **TLB 与缓存影响** | 栈页分散击穿 dTLB，切核冲刷 L1d/L2 | 同 Worker 内所有协程共享单一 OS 栈与同一 L1/L2 工作集 |
| **单次切换延迟** | ~1,000–3,000 ns（1–3 µs） | ~10–20 ns（开销降低约 100 倍） |

K 编译器将每个 `async fn` 降级为一个扁平的**有限状态机结构体**：仅包含一个状态枚举字段与跨 `await` 存活的局部变量，零栈拷贝、零分段栈探测。这也是 `kboot audit` 严禁在 `async fn` 开头插入无意义 `yield_now()` 的硬件原因——每多写一个无谓的 `await`，状态机就多切出一个状态并把寄存器溢写回帧内存。

<!-- KB_LAB:coroutine_unwind -->

---

## 5.2 协作式 `task_scope()` 调度时间片（`serve_concurrent_loop`）

在 `packages/kboot/kboot.k:747-785` 中，`serve_concurrent_loop` 在单 OS 线程上用结构化并发驱动全部连接：

```k
task_scope() { scope =>
    loop {
        if kboot_http::async_server_is_draining(srv) || is_cancelled() {
            kboot_http::async_server_begin_drain(srv);
            break;
        }
        // 当已有活跃协程时，先做 0 ms 非阻塞可读探针，绝不阻塞在 accept()！
        let want_accept = scope.active() == 0 || (lfd > 0 && net::poll_read(lfd, 0) == 1);
        if want_accept {
            let peer = kboot_http::async_server_accept_lease_async(srv, accept_poll_ms).join();
            if kboot_http::async_peer_valid(peer) {
                let _ = scope.spawn(serve_peer_task(peer, app, db, ctx, rl, metrics), max_concurrency);
            }
        }
        // 每轮最多推进 8 步，兼顾高吞吐与亚毫秒级新连接响应
        var steps: i64 = 0;
        while scope.active() > 0 && steps < 8 {
            let _ = scope.step();
            steps += 1;
        }
        if scope.active() > 0 {
            let _ = scope.wait_for(1);   // 全部协程等待 I/O 时挂入 kqueue/epoll，CPU 占用归零
        }
    }
    scope.join_all();                    // 结构化并发屏障：子任务未全部结束绝不退出作用域！
}
```

- **零新连接饥饿、零在途阻塞**：`scope.active() > 0` 时仅当 `net::poll_read(lfd, 0) == 1` 才 `accept()`；
- **空闲零空转**：所有协程等待网卡或数据库时，`scope.wait_for(1)` 让线程在内核休眠，直到网卡中断唤醒；
- **零悬垂引用**：`scope.join_all()` 保证子任务生命期严格嵌套在父作用域之内，彻底消除引用栈上 `app`/`db`/`ctx` 的悬垂指针风险。

---

## 5.3 取消时的严格 LIFO `using`/`dispose()` 展开（`AsyncTaskCancelDispose.tla`）

在异步系统中，`tasks::timeout` 或客户端断连触发的 **`await` 中途取消**是连接泄漏、悬挂事务与死锁的头号元凶：

```k
async fn handle_checkout(ctx: const AppCtx&, req: Request&, resp: Response&) {
    using var permit = await kboot_mesh::bulkhead_acquire_async(ctx.bh, 200);
    if !kboot_mesh::bulkhead_permit_valid(permit) { return; }

    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    using var lock = kboot_orm::lock_acquire_guard(tx.db, "inventory:sku_9", 5000, now_ms());

    // 假设上游 RPC 超时，tasks::timeout 在此挂起点取消当前协程：
    let ok = await charge_gateway_async(req);
    if !ok { return; }
    let _ = kboot_orm::tx_guard_commit(tx);
}
```

无论正常返回、早退还是在 `await charge_gateway_async` 处被取消，编译器都严格按获取的逆序（LIFO）依次调用：`dispose(lock)`（带 `lease_epoch` 释放分布锁）→ `dispose(tx)`（回滚未提交事务）→ `dispose(permit)`（原子归还舱壁许可）。`specs/tla/AsyncTaskCancelDispose.tla` 穷举证明 `StrictLifoUnwind`、`NoDoubleDispose` 与 `ZeroLeaksOnExit`。

---

## 5.4 启动与优雅停机生命周期状态机（`GracefulLifecycle.tla`）

```
booting ──▶ 按优先级升序执行 @OnStart ──▶ listening ──(SIGTERM)──▶ draining (/readyz=503)
   │                                                                        │
   └── (@OnStart 任一失败) ──▶ aborted（绝不开端口！）       (active_conns == 0)──┘
                                                                            ▼
                                                  关闭监听 ──▶ 逆序执行 @OnShutdown ──▶ stopped
```

`specs/tla/GracefulLifecycle.tla` 证明 `ListenRequiresStartupOk`（初始化未完成绝不接流量）与 `ShutdownHooksAfterDrain`（在途请求未归零前绝不关闭连接池或刷出遥测）。

---

下一章：**[第 6 章 · `kqueue`/`epoll` 事件循环、`carry` 流水线与百万 RPS 系统调用均摊 →](ch06-kqueue-epoll-keepalive-pipelining.md)**
