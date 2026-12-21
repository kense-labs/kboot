# 第一卷 · 执行引擎、内存模型与编译期元编程

> **第 1–4 章** · 深入剖析 KBoot 如何将 13 个纯 K 子包编译为单个 `< 500 KB` 原生可执行文件——零垃圾回收、零运行时反射、编译期 `@Injectable` 依赖注入与 `wrap` AOP 织入，以及经 TLA+ 证明的异步取消栈展开机制。

---

## 第 1 章 · 从 `.k` 源码到 `< 500 KB` 原生二进制

### 1.1 托管运行时框架的五重隐性税

在 JVM 或 CLR 全栈框架（Spring Boot、ASP.NET Core）中，服务在监听套接字调用第一次 `accept()` 之前，通常必须支付五重启动与运行时开销：

1. **类加载与程序集校验**：解压并验证数百个 JAR/DLL 到托管堆；
2. **类路径与注解扫描**：通过运行时反射遍历数千个类，寻找 `@RestController`、`@Service`、`@Entity`、`@Transactional`；
3. **动态代理字节码生成**：CGLIB / ByteBuddy / Castle 在运行期动态合成子类并分配虚表，用来承载 AOP 切面；
4. **运行时 IoC 容器构图**：在堆上维护 `HashMap<Type, Object>`，反射调用构造器并装配代理对象；
5. **JIT 预热与分代 GC 抖动**：吞吐量必须经过数千次请求预热才能爬坡，且伴随周期性 Stop-The-World 停顿。

KBoot 从第一性原理出发，**将上述全部五个阶段前移至 K 编译器特化期（Compile-Time Specialization）**——最终产出的二进制里没有类加载器、没有反射元数据表、也没有动态代理类。

### 1.2 双执行后端：TCC JIT（`k test`）与 Clang/LLVM AOT（`k build`）

理解 K 工具链的两套后端，能帮你避免 90% 的开发期与发布期行为差异：

| 执行模式 | 命令 | 底层后端 | 编译耗时 | 核心用途 |
| :--- | :--- | :--- | :---: | :--- |
| **极速迭代 / 测试** | `k test --locked` | 内置 TCC / 快速 JIT | **50–400 ms** | 单元测试、`TestApp`、`make test-fuzz`、`make test-soak` |
| **生产原生发布** | `k build -O3 --lto --cpu=native` | Clang + LLVM LTO | **~1–3 s** | 生产容器镜像（macOS ARM64 **~240 KB**、Linux ARM64 **~285 KB**、Windows x86_64 **~484 KB**） |

**工程纪律（为何 `AGENTS.md` 强制要求值结构体 ABI 规范）**：
小尺寸定长结构体（`DomainError`、`ClaimedJob`、`Principal`、`SpecResult`、`Db`）在 TCC JIT 与 LLVM AOT 下均可按值跨模块零堆分配传递；而向 `const T&` 传参时，**切勿直接传入右值结构体字面量或函数临时返回值**，应先绑定至局部变量 `let`：

```k
// 正确：显式局部绑定在 TCC JIT 与 LLVM AOT 下行为 100% 一致
let err = kboot_ddd::err_not_found("order", "ord_99");
let _ = kboot_http::resp_problem_domain_error(resp, req, err);
```

### 1.3 严格无环的 13 包分层拓扑

KBoot 在 12 个子模块 + 1 个总装配包（`packages/kboot`）之间强制维护严格有向无环图（DAG），由 `k audit` 与 `./build/kboot audit` 自动门禁校验：

```
Layer 0（零内部依赖）:  kboot-ddd, kboot-config
Layer 1（密码与校验）:  kboot-auth (ddd), kboot-validation (ddd)
Layer 2（网络与存储）:  kboot-http (ddd, config, auth, validation),
                       kboot-orm  (ddd, config, auth)
Layer 3（运行时引擎）:  kboot-realtime, kboot-inertia, kboot-queue,
                       kboot-workflow, kboot-mesh
Layer 4（总装配与 CLI）: kboot（组合全部 12 包 + prelude.k）, kboot-cli
```

由于 `packages/` 下强制 **0 个 `.c`/`.h`/`.cpp` 文件**（`make pure-k-check`）且依赖完全无环，LLVM LTO 能把整个框架与业务代码视作单一优化单元，直接把热路径装饰器、Prefix8 路由匹配与 `checkfree fn` 安全内核内联进调用点。

---

## 第 2 章 · 内存布局解剖：定长栈、`root struct` Arena 与原子 Slab

《CLR via C#》最经典的一章是讲清**栈上值类型**与**托管堆引用类型**的内存布局差异。KBoot 没有托管 GC 堆，框架中每一个核心数据结构都严格归属于**四种确定性内存原型**之一。

### 2.1 原型一：定长栈上结构体（`u8[..N]`）

凡是要放进数组、跨越 `async fn` 挂起点或在 `task_scope()` 并发子任务间按值传递的领域对象，都不能直接包含动态堆向量（`u8[>..]`）。KBoot 使用**定长有界内联数组**：

```k
@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)       id: u8[..63] = "",
    @Indexed    @Column("email", "TEXT", false)    email: u8[..127] = "",
    @Column("amount_cents", "INTEGER", false)      amount_cents: i64 = 0,
    @Column("version", "INTEGER", false)           version: i64 = 1,
    @Column("updated_at_ms", "INTEGER", false)     updated_at_ms: i64 = 0,
}
```

- **零 `malloc`/`free`**：构造 `Order { .. }` 仅在栈上占一块连续内存（约 224 字节）；
- **UTF-8 安全截断**：`kboot_ddd::clip` 与 `kboot_config::clip_utf8` 按 UTF-8 续字节掩码 `(s[end] & 0xC0) == 0x80` 回退，绝不劈裂中文或多字节字符；
- **极高缓存局部性**：扫描 100 行订单记录全程命中连续 L1/L2 缓存行，无指针跳转。

### 2.2 原型二：`root struct` 紧凑 Arena 容器（`Config`、`UnitOfWork`、`ValidationBag`）

对于确实需要动态扩容的顶层容器（如承载任意数量 `.env` 键值的 `kboot_config::Config`），KBoot 采用 K 的 `root struct`——每个动态字段均为绑定到词法作用域的独立存储根：

```
Config (root struct)
├── entries: ConfigEntry[>..<]   -> [{ key: u8[..127], val_off: i64, val_len: i64 }, ...]
├── arena:   u8[>..]             -> 连续紧凑 UTF-8 字节池（"KSpace8080true..."）
└── index:   i64[>..<]           -> 2 的幂次开放寻址哈希表（-1 表示空槽）
```

**为何采用单一 Arena 而不是字符串数组？**
避免为每个环境变量单独触发一次堆分配；重复覆写同名键时，`config_compact_arena` 以 O(N) 压缩废弃碎片，确保长周期运行配置热更新不发生内存膨胀。

### 2.3 原型三：栈内联快路径 + 溢出堆 Slab（`Request` 与 `Response`）

查看 `packages/kboot-http/kboot_http.k:5238-5295` 中真实异步 `Request` 与 `Response` 的字节排布：

```
struct Request（约 4.5 KB 栈内联，可 100% 跨越 `await` 安全借用）
├── method[16] + method_len         （HTTP 方法）
├── path[256] + path_len            （请求路径）
├── query[256] + query_len          （原始查询串）
├── remote_ip[64], auth[256], org_id[64], project_id[64], traceparent[64], mtls_cn[64]
├── param0[128] + param_buf[256] + param_k0/k1/v0/v1[8]  （最多 8 个零分配路径参数）
├── raw_hdrs[1024] + raw_hdrs_len   （请求头缓冲）
├── body[2048] + body_len           <-- 快路径：99% 的 JSON API 请求零 malloc！
└── body_ext_ptr: u64, body_ext_len <-- 溢出路径：超过 2048 B 自动转 ffi::alloc，
                                        离开 using 作用域时由 dispose(req) 确定性释放！
```

**背后的一性原理**：
1. K 的异步借用检查器要求跨越 `await` 点的借用实参拥有单一稳定的底层布局，纯定长结构体天然满足该约束；
2. 超过 2 KB 的大请求体（或 `Response.body[3072]` 超过 3 KB 的大响应体）透明溢出到 `body_ext_ptr`，搭配 `using var req = Request { .. };` 保证无论正常结束、早退还是 `await` 取消，`dispose(req)` 必然释放溢出内存。

### 2.4 原型四：无锁 / 原子堆 Slab 句柄（`Bulkhead`、`TokenBucket`、`PgAsyncPool`、`DiSession`）

跨多个 `task_scope()` 协程或 OS 线程共享的并发控制原语，必须表现为**可按值廉价拷贝的轻量句柄（`ptr: u64`）**，指向一块 8 字节对齐的原子 `i64` Slab。下表列出 KBoot 中 5 个经 TLA+ 验证的真实 Slab 偏移映射：

| 句柄类型 | Slab 字节数 | 精确 8 字节字偏移映射（`ptr + offset`） | 对应 TLA+ 规约 |
| :--- | :---: | :--- | :--- |
| **`Bulkhead`**（`kboot_mesh.k:2042`） | 56 B（7 字） | `[0]=lock, [8]=max_conc, [16]=in_flight, [24]=waiters, [32]=rejected, [40]=closed, [48]=gen` | `AsyncBulkheadIsolation.tla` |
| **`TokenBucket`**（`kboot_mesh.k:2330`） | 64 B（8 字） | `[0]=lock, [8]=cap_milli, [16]=refill_per_sec, [24]=tokens_milli, [32]=last_refill_ms, [40]=consumed, [48]=rejected, [56]=closed` | `TokenBucketLimiter.tla` |
| **`WorkerPoolControl`**（`kboot_queue.k:1136`） | 48 B（6 字） | `[0]=stopping, [8]=in_flight, [16]=claimed, [24]=completed, [32]=failed, [40]=max_concurrency` | `AsyncWorkerPoolDrain.tla` |
| **`DiSession`**（`kboot_config.k:1697`） | 192 B（24 字） | `[0]=status, [8]=depth, [16]=max_depth, [24]=resolved, [32]=overrides, [40]=closed, [48..175]=active_stack[16]` | `DiGraphResolution.tla` |
| **`PgAsyncPool`**（`kboot_orm.k:6402`） | 1,088 B（136 字） | 头部 `[0..56]`（8 字：`lock, closed, max_conns, active, idle, checkouts, stale_rej, timeouts`）+ 32 槽 × 4 字（`state, sock, lease_gen, reserved`） | `PgAsyncPool.tla` |

每一个 Slab 句柄都实现了 `fn dispose(h: Handle&)`，因此 `using var bh = kboot_mesh::bulkhead_open(16);` 既能像栈守卫一样自动回收内存，又能按值安全传入多个并发异步任务。

---

## 第 3 章 · 编译期元编程、AOP 切面织入与 `@Injectable` 依赖注入

### 3.1 `const for` 与 `decorated<D, namespace Scope>` 的展开真相

当你写下：

```k
@Get("/v1/orders/{id}")
@RequireRole("operator")
@Throttle(60, 60000)
async fn kboot_routes::get_order(ctx: const AppCtx&, req: Request&, resp: Response&) { ... }
```

KBoot **不会**在运行时构造字符串路由表或保留反射元数据。编译器在特化 `kboot_http::dispatch_routes_guarded` 时遇到：

```k
const for <FnName, Handler, Meta> in decorated<Get, namespace kboot_routes> {
    if async_match_route("GET", Meta.path, req) {
        await Handler(ctx, req, resp);
        return true;
    }
}
```

编译器会直接将其展开为一连串线性 `if / else if` 直接函数调用，`Meta.path` 成为编译期字符串常量，`Handler` 成为静态直调目标（LLVM LTO 可直接内联）。20 条路由的匹配过程没有任何虚表跳转或堆分配。

### 3.2 零代理编译期 AOP（`wrap { await next() }`）

Spring AOP 依赖运行时动态代理（CGLIB / JDK Proxy），存在同类自调用失效、`private` 方法无法拦截以及每次调用构建拦截器链的开销。KBoot 直接依托 K 原生 `wrap` 装饰器（`packages/kboot-config/kboot_config.k:765-779, 1645-1675`）：

```k
decorator Timed(metric: const u8[:]) on async fn {
    wrap {
        let _timed_t0 = clock_ns();
        defer aop_record_timed(metric, _timed_t0);
        return await next();
    }
}

decorator AuditLog(action: const u8[:]) on async fn {
    wrap {
        let _audit_t0 = clock_ns();
        defer aop_record_audit(action, _audit_t0);
        return await next();
    }
}
```

当你在异步函数上叠加 `@Timed("billing.compute_tax")` 与 `@AuditLog("billing.compute_tax")` 时，编译器直接把切面织入目标函数体内部：

```k
// 编译期展开后的等价逻辑（零代理对象、零虚表、自调用同样生效）
async fn compute_tax(cents: i64) -> i64 {
    let _timed_t0 = clock_ns();
    defer aop_record_timed("billing.compute_tax", _timed_t0);
    {
        let _audit_t0 = clock_ns();
        defer aop_record_audit("billing.compute_tax", _audit_t0);
        return cents / 10;
    }
}
```

由于计时与审计落账写在 `defer` 中，即便下游 RPC 超时触发 `async` 取消，切面也 100% 完整收口。

### 3.3 编译期 `@Injectable` 依赖注入引擎解剖

K 语言刻意设计为**没有类继承、没有 `interface` / `trait`、没有运行时虚表**。那么 KBoot 如何在零反射的前提下实现 Angular/NestJS 风格的 `@Injectable` + `@Inject` + `@Provide` + `@Override` 自动装配？

核心位于 `packages/kboot-config/kboot_config.k:1681-1990` 的三段式编译期机制：

1. **字段类型见证绑定（Witness Binding）**：遍历 `const for <FName, A, FMeta> in decorated<Inject, T>` 时，把字段默认值 `out.A` 作为见证参数传给 `di_resolve_field(cfg, out.A, FMeta.token, di)`，编译器借此把泛型参数 `F` 精确绑定为字段 `A` 的具体类型；
2. **编译期类型等价分发（`const if same<Dst, Src>`）**：`di_assign_if_same<Dst, Src>` 仅在 `Dst` 与 `Src` 类型完全一致时才编译赋值分支，其余不匹配分支被直接裁剪；
3. **严格优先级与活动栈环检测（`DiSession`）**：
   - 解析顺序固定为：**`@Override`（`kboot_overrides` 测试替身）→ `@ProvideSync`（`kboot_providers` 同步工厂）→ `@Provide`（`kboot_providers` 异步工厂）→ 递归 `@Injectable` 服务（`kboot_services`）**；
   - 每次递归解析前，`di_push_key(di, key)` 对键做 FNV-1a 哈希并扫描 `active_stack[0..depth]`，一旦命中即返回 `DI_ERR_CYCLE`（`2`）阻止栈溢出；退出路径通过 `defer di_pop_key(di)` 严格弹出。

```k
import kboot.prelude;

@ProvideSync("primary_db")
fn kboot_providers::make_db(cfg: const AppCfg&) -> Db { ... }

@Override("primary_db") // 仅在测试文件中声明：零侵入替换生产 DB Provider
fn kboot_overrides::mock_db(cfg: const AppCfg&) -> Db { ... }

@Injectable("singleton")
struct kboot_services::OrderRepo {
    @Inject("primary_db") db: Db = Db { .. },
}

@Injectable("singleton")
struct kboot_services::OrderService {
    @Inject("primary_db") db: Db = Db { .. },
    @Inject("")           repo: kboot_services::OrderRepo = kboot_services::OrderRepo { .. },
}

// 一行完成全依赖图异步装配
let svc, ok = await kboot_config::di_wire<kboot_services::OrderService>(cfg);
```

**形式化证明（`specs/tla/DiGraphResolution.tla` — 大状态空间 272 态 PASS）**：
- `NoCycleAccepted`：活动栈内任意两个不同位置绝不会出现相同键；
- `OverrideTakesPrecedence`：凡是存在 `@Override` 的 token，生产 `@Provide` 绝不会被误调；
- `StackCleanOnDone`：无论正常完成还是因环路中止，退出时活动栈深度必严格归 `0`。

---

## 第 4 章 · 异步优先协程、`task_scope()` 与 `using`/`dispose()` 取消展开

### 4.1 协同式 `task_scope()` 驱动原理（为什么朴素循环会饿死连接）

在 `packages/kboot/kboot.k:747-785` 中，`serve_concurrent_loop` 基于 `task_scope()` 托管并发 HTTP/1.1 长连接：

```k
task_scope() { scope =>
    loop {
        if kboot_http::async_server_is_draining(srv) || is_cancelled() {
            kboot_http::async_server_begin_drain(srv);
            break;
        }
        let want_accept = scope.active() == 0 || (lfd > 0 && net::poll_read(lfd, 0) == 1);
        if want_accept {
            let peer = kboot_http::async_server_accept_lease_async(srv, accept_poll_ms).join();
            if kboot_http::async_peer_valid(peer) {
                let _ = scope.spawn(serve_peer_task(peer, app, db, ctx, rl, metrics), max_concurrency);
            }
        }
        var steps: i64 = 0;
        while scope.active() > 0 && steps < 8 {
            let _ = scope.step();
            steps += 1;
        }
        if scope.active() > 0 { let _ = scope.wait_for(1); }
    }
    scope.join_all();
}
```

**为什么要写成 `scope.active() == 0 || net::poll_read(lfd, 0) == 1`？**
- 若在 `scope.active() > 0` 时仍阻塞在 `accept(50ms)` 上，所有在途 Keep-Alive 请求每步都会被迫空等 50 ms；
- 若在循环内不主动调用 `scope.step()` 与 `scope.wait_for(1)`，已 `spawn` 的子任务在停机 `scope.join_all()` 前将得不到推进；
- 仅在空闲时阻塞等待新连接，忙碌时零阻塞探测监听 fd 并在每轮推进最多 8 步就绪任务，既保证零线程爆炸，又把尾延迟压到亚毫秒级。

### 4.2 `await` 中途取消的严格 LIFO 栈展开

设想一个处理器同时持有外层 TCP 连接（`using var sock = ...`）与内层数据库事务（`using var tx = kboot_orm::tx_guard_begin(db)`），随后在 `await` 上游 RPC 时触发 `tasks::timeout` 取消：

```
获取顺序:  [1] 外层 TcpSocket   ──▶  [2] 内层 TxGuard（BEGIN）
                   ▼ await 中途触发取消！
释放顺序:  [2] dispose(tx)   ──▶ 先 ROLLBACK 未提交事务
           [1] dispose(sock) ──▶ 再 close(fd) 关闭套接字（严格 LIFO）
```

`specs/tla/AsyncTaskCancelDispose.tla` 穷举证明了四条铁律：终态零资源泄漏、幂等 `dispose()` 至多执行一次、取消必回滚未提交事务、严格按内层先于外层的 LIFO 顺序展开。

### 4.3 声明式启停钩子围栏（`GracefulLifecycle.tla`）

`kboot::serve_app` 在 `@OnStart` 与 `@OnShutdown`（`namespace kboot_lifecycle`）之间建立严格屏障：

```
init ──(@OnStart 全部成功)──▶ started ──(打开监听)──▶ serving ──(SIGTERM/排空)──▶ draining
 │                                                                                  │
 └─(@OnStart 任一失败)──▶ aborted（监听端口绝不打开！）       （等待 activeConns == 0）─┘
                                                                                    ▼
                                                            关闭监听 ─▶ @OnShutdown ─▶ stopped
```

`specs/tla/GracefulLifecycle.tla` 严格证明 `ListenRequiresStartupOk`（未初始化完成前绝不接流量）与 `ShutdownHooksAfterDrain`（在途请求全部归零前绝不执行 `@OnShutdown` 销毁连接池）。

### 4.4 第一卷反模式与排障清单

| 反模式 | 真实故障表现 | KBoot 第一性原理正解 |
| :--- | :--- | :--- |
| 向 `const T&` 直接传入右值结构体字面量 | TCC JIT 与 AOT 降级行为差异 | 先绑定到 `let x = ...;` 再按引用传入 |
| 把含 `u8[>..]` 字段的结构体传给 `scope.spawn` | 异步借用检查报错（非稳定所有者） | 使用定长 `u8[..N]` 或原子 Slab 句柄（`ptr: u64`） |
| 在 `async fn` 开头插入无意义的 `yield_now()` 样板 | 多拆一层协程状态机（`kboot audit` 自动拦截） | 仅对真实 I/O 或定时器执行 `await` |
| 在 `db.transaction() { ... }` 尾随块里写 `return` | 提前返回绕过尾随错误提交/回滚契约 | 优先使用 `using var tx = kboot_orm::tx_guard_begin(db);` + 显式 `tx_guard_commit(tx)` |

---

下一卷：**[第二卷 · 网络 Reactor、线协议栈与纯 K 密码学内核 →](part2-network-protocols-security.md)**
