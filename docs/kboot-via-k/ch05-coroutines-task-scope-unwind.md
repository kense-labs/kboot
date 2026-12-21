# Chapter 5 · Stackless Coroutines, `task_scope()` & `using`/`dispose()` Unwind

Why does KBoot default every primary decorator (`@Get`, `@Post`, `@Job`, `@WorkflowDef`, `@CommandHandler`) to `async fn` while reserving `*Sync` (`@GetSync`, `@JobSync`) as explicit escape hatches? The answer lies in the hardware difference between **preemptive OS thread context switches** and **compiler-lowered stackless coroutine state machines**.

---

## 5.1 OS Thread Context Switch vs Stackless Coroutine State Machine

Consider serving 10,000 idle Keep-Alive HTTP/WebSocket connections:

| Hardware Dimension | Thread-per-Connection (OS Threads) | KBoot `async fn` + `task_scope()` |
| :--- | :--- | :--- |
| **Virtual / Physical Stack** | 8 MiB virtual / 16–64 KiB physical committed per thread (~160–640 MB for 10K conns) | Exact live variables across `await` only (~4–8 KB per active request) |
| **Switch Mechanism** | Kernel trap -> save all GPRs + SIMD/FPU + SP/PC + kernel scheduler runqueue -> restore | User-space `switch (frame->state)` jump (~10–20 ns, 0 kernel traps) |
| **TLB & Cache Impact** | Context switch + stack page scatter thrash dTLB and evict L1d/L2 | All fibers on one worker share one OS stack and one L1/L2 cache working set |
| **Latency per Switch** | ~1,000–3,000 ns (1–3 µs) | ~10–20 ns (~100x cheaper) |

When the K compiler compiles an `async fn`, it lowers the function into an explicit **finite state machine struct** containing:
1. A compact integer `state` discriminant (one state per `await` suspension point).
2. Only the local variables that stay live across an `await` boundary.
3. No runtime stack copying and no segmented stack probes.

This is why putting unnecessary `yield_now()` calls in `async fn` is an anti-pattern flagged by `kboot audit`: every artificial `await` splits the state machine into extra states and spills live registers into the coroutine frame unnecessarily.

<!-- KB_LAB:coroutine_unwind -->

---

## 5.2 Cooperative `task_scope()` Scheduling Quantum (`serve_concurrent_loop`)

Inside `packages/kboot/kboot.k:747-785`, `serve_concurrent_loop` drives accepted connections on a single OS worker thread using structured concurrency:

```k
task_scope() { scope =>
    loop {
        if kboot_http::async_server_is_draining(srv) || is_cancelled() {
            kboot_http::async_server_begin_drain(srv);
            break;
        }
        // Avoid blocking on accept() while existing peers have runnable work!
        let want_accept = scope.active() == 0 || (lfd > 0 && net::poll_read(lfd, 0) == 1);
        if want_accept {
            let peer = kboot_http::async_server_accept_lease_async(srv, accept_poll_ms).join();
            if kboot_http::async_peer_valid(peer) {
                let _ = scope.spawn(serve_peer_task(peer, app, db, ctx, rl, metrics), max_concurrency);
            }
        }
        // Bounded step quantum (max 8 steps/tick) keeps accept() latency sub-millisecond
        var steps: i64 = 0;
        while scope.active() > 0 && steps < 8 {
            let _ = scope.step();
            steps += 1;
        }
        if scope.active() > 0 {
            let _ = scope.wait_for(1);   // Sleeps in kqueue/epoll up to 1 ms when all fibers await I/O
        }
    }
    scope.join_all();                    // Structured concurrency: NEVER exits with orphaned child tasks!
}
```

Inspect the two hardware-level scheduling guards in this loop:
- **Zero accept starvation**: When `scope.active() > 0`, the loop performs a **non-blocking 0 ms readiness probe** (`net::poll_read(lfd, 0) == 1`) before calling `accept()`, so an idle listener never blocks active Keep-Alive connections.
- **Zero CPU spin when idle**: When all active fibers are suspended on network or DB sockets, `scope.wait_for(1)` parks the thread inside the kernel (`kqueue`/`epoll`) so CPU usage drops to 0% until an NIC interrupt wakes a descriptor.
- **Structured concurrency barrier**: `scope.join_all()` guarantees that no child fiber can outlive `task_scope()`—making dangling pointers to stack-allocated `app`, `db`, or `ctx` impossible.

---

## 5.3 Strict LIFO `using`/`dispose()` Unwind Under Cancellation (`AsyncTaskCancelDispose.tla`)

In async systems, **mid-`await` cancellation** (triggered by `tasks::timeout`, client disconnect, or sibling failure) is the #1 source of leaked file descriptors, stuck transactions, and orphaned locks.

```k
async fn handle_checkout(ctx: const AppCtx&, req: Request&, resp: Response&) {
    using var permit = await kboot_mesh::bulkhead_acquire_async(ctx.bh, 200);
    if !kboot_mesh::bulkhead_permit_valid(permit) { return; }

    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    using var lock = kboot_orm::lock_acquire_guard(tx.db, "inventory:sku_9", 5000, now_ms());

    // Suppose tasks::timeout cancels this fiber RIGHT HERE during an upstream RPC:
    let ok = await charge_gateway_async(req);
    if !ok { return; }
    let _ = kboot_orm::tx_guard_commit(tx);
}
```

Whether `handle_checkout` exits via normal return, early `if !ok { return; }`, or cancellation at `await charge_gateway_async(req)`, the compiler emits deterministic **strict LIFO unwind calls**:
1. `dispose(lock)` -> releases `_kboot_locks` fenced by `lease_epoch`
2. `dispose(tx)` -> rolls back uncommitted SQLite transaction
3. `dispose(permit)` -> decrements `Bulkhead.in_flight` atomically

`specs/tla/AsyncTaskCancelDispose.tla` exhaustively verifies that cancellation at *any* suspension point executes every active destructor in exact reverse acquisition order (`StrictLifoUnwind`) with zero double-dispose (`NoDoubleDispose`) and zero leaked handles (`ZeroLeaksOnExit`).

---

## 5.4 Startup & Graceful Shutdown State Machine (`GracefulLifecycle.tla`)

```
booting ──▶ running @OnStart (ascending priority) ──▶ listening ──(SIGTERM)──▶ draining (readyz=503)
   │                                                                                  │
   └── (@OnStart fails) ──▶ aborted (socket NEVER binds!)        (active_conns == 0)──┘
                                                                                      ▼
                                                             close listener ──▶ @OnShutdown (reverse) ──▶ stopped
```

`specs/tla/GracefulLifecycle.tla` proves two deployment safety properties:
- **`ListenRequiresStartupOk`**: If database migrations, config validation, or any `@OnStart` hook fails, the TCP listening socket never opens (Kubernetes readiness never turns green).
- **`ShutdownHooksAfterDrain`**: `@OnShutdown` hooks (closing pools, flushing OTLP span batches) never run until `active_conns == 0`, eliminating "connection pool closed while handler still running" panics during rolling updates.

---

Next: **[Chapter 6 · `kqueue`/`epoll` Reactor, Pipelined `carry` & 1M RPS Syscall Amortization →](ch06-kqueue-epoll-keepalive-pipelining.md)**
