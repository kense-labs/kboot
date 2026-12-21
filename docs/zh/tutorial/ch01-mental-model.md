# 第 1 章：KBoot 心智模型、零反射与 5 大命名空间

> 本章目标：彻底理解 KBoot 为何无需运行时反射或依赖注入容器，掌握 `import kboot.prelude;` 与 5 大约定命名空间，避开 K 语言 `root struct` 与尾随代码块（Trailing Block）两大核心工程陷阱，并跑通第一个带完整单元测试的 KBoot 服务。

## 1.1 为什么 KBoot 选择“编译期零反射”

主流全栈框架（Spring Boot、NestJS、FastAPI、Laravel）大多在进程启动时通过运行时反射或元数据字典扫描装饰器、构建路由表、拼装 ORM SQL 并将 DTO 字段动态绑定到内存对象。这套机制带来三笔隐性账单：

1. **冷启动扫描开销**：路由与实体上百后，启动耗时动辄数百毫秒到数秒，无法做到 Serverless / 边缘节点的毫秒级弹性拉起。
2. **类型错误延迟到运行时**：少写一个字段或拼错列名，往往直到上线后收到特定请求才抛异常。
3. **重运行时与内存税**：JVM / V8 / Python 解释器加上第三方 ORM / HTTP / 加密依赖，常驻内存数十至数百 MB，难以交付为可审计的单文件原生二进制。

KBoot 利用 K 语言（`klang >= 0.8.3`）原生的 **编译期反射**（`const for` + `decorated<...>` + `fields<T>` + `has_decorator<...>`），把“扫路由、建表 DDL、校验规则、序列化字段、任务与工作流注册”全部前移到编译期静态展开：

| 传统全栈框架（运行时反射） | KBoot（编译期零反射 + 100% Pure K） | 工程收益 |
| :--- | :--- | :--- |
| 启动时扫描注解、动态建路由树 | `const for` 在编译期生成 Prefix8 静态路由分发与 `/openapi.json` | 20 路由匹配 80.1M ops/s，启动零扫描 |
| 运行时拼装 `INSERT` / `SELECT` | `fields<T>` 编译期按 `@Table` / `@Column` 展开绑定代码 | 列类型不匹配在 `k check` 阶段直接报错 |
| 外部 OpenSSL / hiredis / Temporal 依赖 | 13 个子包全部 100% Pure K（`make pure-k-check` 强制 0 C/C++） | 单二进制 `< 500 KB`（strip 后），零 GC 停顿 |

## 1.2 一行 `import kboot.prelude;` 解锁全部无前缀装饰器

K 语言的 `type` 别名完整保留名义身份与装饰器语义。`packages/kboot/prelude.k` 刻意不声明外层 `namespace`，将 13 个子包中最常用的装饰器与核心类型以零前缀形式暴露出来：

```k
import std;
import kboot;
import kboot.prelude; // 解锁裸 @Get / @Post / @Table / @Aggregate / @Required / @Job / @WorkflowDef
import kboot_ddd;
import kboot_orm;
import kboot_http;
import kboot_config;
```

> **重要提醒（`@Patch` vs `kboot_validation::Patch<T>`）**：
> 在 `kboot.prelude` 中，`Patch` 绑定的是 HTTP 路由装饰器 `kboot_http::Patch`（即 `@Patch("/v1/items/{id}")`）。因此三态局部更新枚举必须显式写作 `kboot_validation::Patch<T>`，避免命名冲突。

`kboot.prelude` 已导出的核心类型别名包括：`Request`、`Response`、`RateLimiter`、`Db`、`DistributedLock`、`WsHub`、`PresenceRegistry`、`WakeHub`、`CircuitBreaker`、`ServiceInstance`、`DomainError`、`UnitOfWork`、`EventCollector`、`AggregateMeta`、`EntityId`、`Money`、`CorrelationContext`、`ValidationBag`、`QueryBuilder`、`ClaimedJob`、`WorkflowHandle`、`InertiaPage`、`Config`、`ConfigReport`、`Metrics`、`Logger`、`JwtKeyRing`、`Principal`、`ResourceAcl`、`GrantEntry`。

## 1.3 五大编译期约定命名空间（Zero-Boilerplate Discovery）

KBoot 通过 **5 个约定命名空间** 让编译器在零手工注册表的前提下发现全部业务组件：

| 约定命名空间 | 对应装饰器 | 消费引擎 | 运行期效果 |
| :--- | :--- | :--- | :--- |
| `kboot_models::*` | `@Table` / `@PrimaryKey` / `@Column` / `@Indexed` | `kboot_orm::auto_migrate_models` | `kboot::bootstrap_app(db)` 自动执行建表与索引 DDL |
| `kboot_routes::*` | `@Get` / `@Post` / `@Put` / `@Patch` / `@Delete` / `@RequireAuth` / `@RequireRole` / `@Throttle` / `@OpenApi` | `kboot_http::dispatch_routes_guarded` + `openapi_json` | 按路径特异性优先匹配、鉴权限流、自动产出 `/openapi.json` |
| `kboot_listeners::*` | `@EventListener("event.name")` | `kboot_ddd::uow_dispatch_listeners` | `uow.commit()` 后自动按事件名投递给所有订阅者 |
| `kboot_jobs::*` | `@Job("queue", max_retries)` / `@Scheduled("cron", "name")` | `kboot_queue::run_worker_once` / `tick_scheduled_jobs` | 持久化 Worker 自动反序列化载荷并按函数叶名派发 |
| `kboot_workflows::*` | `@WorkflowDef("name", version)` | `kboot_workflow::dispatch_workflow` | 持久化工作流引擎自动定位编排函数并支持崩溃重放 |

## 1.4 必须牢记的两条 K 语言核心铁律

在写第一行正式业务代码前，先记住 K 编译器强制执行的两条铁律——90% 的初学者报错都来自它们：

### 铁律一：`root struct` 只能作为局部或模块级变量存在

KBoot 中持有动态容器或内部索引表的核心类型都声明为 `root struct`（例如 `Request`、`Response`、`Config`、`ConfigReport`、`Metrics`、`ValidationBag`、`JwtKeyRing`、`InertiaPage`、`WsHub`、`PresenceRegistry`、`WakeHub`、`UnitOfWork`、`EventCollector`、`RateLimiter`、`QueryBuilder`）。

**编译器规则**：
1. **绝不能**把 `root struct` 作为字段嵌套进另一个普通 `struct`（例如 `struct AppCtx { metrics: Metrics }` 会直接编译报错）。
2. **绝不能**从函数按值返回 `root struct`（例如 `fn make_req() -> Request` 会报 `can only be owned by a local or global variable; return a reference instead`）。

**正确做法**：在 `main()` 局部变量或模块级 `var g_... = ...;` 中声明，再以可变引用 `&` 或只读引用 `const &` 传入函数：

```k
// 正确：模块级或 main() 局部持有，按引用传递
var g_metrics = Metrics { .. };

struct AppCtx {
    db: Db, // Db 是轻量句柄 struct，可安全嵌套
    jwt_secret: u8[..127] = "dev-secret",
}

fn fill_request(req: Request&, method: const u8[:], path: const u8[:]) {
    let _ = req.reset();
    req.method = kboot_ddd::clip(method, 15);
    req.path = kboot_ddd::clip(path, 511);
}
```

### 铁律二：尾随代码块（Trailing Block）禁止写 `return`

KBoot 大量使用零开销尾随代码块表达事务、分布锁、工作流步骤与熔断调用：
- `db.transaction() { ... }`
- `db.with_lock("key", 5000, now_ms) { ... }`
- `cb.call(now_ms) { ... }`
- `kboot_workflow::wf_step(db, wf_id, "hold", out_buf) { out => ... }`

在 K 语言中，尾随代码块中的 `return` 会**直接返回外层宿主函数**，跳过事务提交/回滚或锁释放包装！尾随代码块必须用**最后一个表达式**作为返回值：

```k
// 错误：在 transaction 块内写 return 会直接跳出 create_order！
// let tx_err = db.transaction() { return db.insert(order); };

// 正确：最后一行表达式作为事务块返回值
let tx_err = db.transaction() {
    db.insert(order).and_then() { enqueue_receipt(db, order) }
};
```

## 1.5 实战：编写并测试你的第一个 KBoot 应用

使用内置 CLI 脚手架或手动创建一个最小项目：

```bash
./build/kboot doctor
./build/kboot new hello_kboot
cd hello_kboot
```

核心入口 `main.k` 仅需不到 45 行即可拥有 `/healthz`、`/readyz`、`/metrics`、`/openapi.json` 以及一个受鉴权与限流保护的业务端点：

```k
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_http;
import kboot_orm;

@Table("notes")
struct kboot_models::Note {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",
    @Column("body", "TEXT", false)
    body: u8[..255] = "",
}

struct AppCtx {
    db: Db,
}

@Query("notes.count")
struct CountNotesQuery {}

@QueryHandler("notes.count")
async fn kboot_queries::ask(ctx: const AppCtx&, q: CountNotesQuery) -> i64, DomainError {
    let _ = q;
    return kboot_orm::count_models<kboot_models::Note>(ctx.db);
}

@Get("/v1/ping")
@OpenApi("Health ping with database note count", "System")
async fn kboot_routes::ping(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let _ = req;
    let total, err = await kboot_ddd::dispatch_query<i64>(ctx, CountNotesQuery {});
    if !err.is_ok() { let _ = resp.error(err); return; }
    var out: u8[>..] = [];
    format(out, "{\"pong\":true,\"notes\":", total, "}");
    let _ = resp.json(200, out[..]);
}

fn main() {
    var cfg = Config { .. };
    let _ = cfg.load_dotenv_file(".env", false);
    var app = kboot::configure("HelloKBoot", "0.1.0");
    let _ = app.with_db("hello.db").apply_config(cfg);

    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 || !kboot::bootstrap_app(db).is_ok() { exit(1); }

    var ctx = AppCtx { db: db };
    var rl = RateLimiter { .. };
    var metrics = Metrics { .. };
    exit(kboot::serve_app(app, db, ctx, rl, metrics, 10000) { c, req, resp, role =>
        let _ = c; let _ = req; let _ = resp; let _ = role;
        true
    });
}
```

## 1.6 编写零端口占用的内存集成测试

利用 `kboot::handle_app_request`，无需真正绑定 TCP 端口即可在毫秒内完整测试路由、鉴权、校验与数据库交互：

```k
// tests/test_ping.k
using var db = kboot_orm::db_open_using(":memory:");
assert(db.handle != 0 && kboot::bootstrap_app(db).is_ok());

var app = kboot::configure("HelloKBoot", "0.1.0");
var ctx = AppCtx { db: db };
var rl = RateLimiter { .. };
var metrics = Metrics { .. };
var req = Request { method: "GET", path: "/v1/ping", .. };
var resp = Response { .. };
kboot::handle_app_request(app, db, ctx, rl, metrics, req, resp) { c, r, s, role =>
    let _ = c; let _ = r; let _ = s; let _ = role; true
}
assert(resp.status == 200 && find(resp.body, "\"pong\":true") >= 0);
```

## 1.7 动手练习

1. 在 `kboot_models::Note` 上新增 `@Indexed @Column("tag", "TEXT", false) tag: u8[..31] = "general"`，通过 `kboot_orm::create_table_sql<kboot_models::Note>` 观察生成的建表 SQL。
2. 尝试把 `Metrics` 错误地放进 `AppCtx` 字段并运行 `k check main.k`，亲眼确认编译器给出的 `root struct` 诊断信息。
3. 请求内置端点 `GET /openapi.json` 与 `GET /readyz`，验证无需手写任何 OpenAPI YAML 即可看到 `/v1/ping` 的完整 Schema。

- 下一章：[第 2 章 · HTTP 路由、鉴权与 128B LUT 校验](ch02-http-validation.html)
- 延伸参考：[kboot 总装配与 5 大命名空间](../packages/kboot.html) · [kboot 生命周期与优雅停机](../packages/kboot-lifecycle.html)
