# 10 分钟快速上手

在 10 分钟内从零搭建、运行并热重载你的第一个 100% 纯 K 声明式 KBoot 服务。

## 1. 环境准备

- 已安装 **K 语言工具链（`k` >= 0.8.3）** 且在 `PATH` 中可见（参考 [K 语言安装说明](https://github.com/kense-labs/klang)）。
- 系统级 **SQLite3 动态库**（macOS 与主流 Linux 发行版均自带；Windows 使用 `sqlite3.dll`）。KBoot 全部包均无需 C 编译器或第三方头文件 SDK。

递归克隆主仓库及全部 12 个子模块，并执行完整门禁测试：

```bash
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot
make all
```

`make all` 将依次执行：
1. `make pure-k-check` — 校验 `packages/` 下存在 `0` 个 `.c`/`.h`/`.cpp` 文件。
2. `make lock` 与 `make audit` — 锁定并审计全部工作区依赖。
3. `make test` 与 `make test-e2e` — 运行全部 13 个子包单元测试与全平台原生多线程端到端测试。
4. `make build-cli` — 使用 `-O3 --lto --cpu=native` 编译 `./build/kboot` 并运行 `./build/kboot doctor`。

## 2. 使用 `kboot new` 与 `make:*` 生成项目骨架

```bash
./build/kboot doctor
./build/kboot new acme-billing
cd acme-billing
```

在任意 KBoot 项目中，可随时生成符合 DDD 规范的业务构件：

```bash
./build/kboot make:aggregate billing Invoice
./build/kboot make:controller billing Invoices
./build/kboot make:job billing charge_card
./build/kboot make:workflow payout_saga
```

## 3. 45 行写出完整声明式纯 K 服务

仅需一行 `import kboot.prelude;`，即可使用无前缀的编译期类型化装饰器（`@Table`、`@Post`、`@Get`、`@Required`、`@Email`、`@Throttle`、`@OpenApi`、`@Job`），零运行时反射：

```k
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_http;
import kboot_orm;

@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",

    @Indexed @Column("customer_email", "TEXT", false)
    customer_email: u8[..127] = "",

    @Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,
}

@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,
}

struct AppCtx { db: Db }

// 应用层 — CQRS 写模型处理器（独占 `using var tx` 事务与持久化边界）
@CommandHandler("orders.create")
async fn kboot_commands::execute(ctx: const AppCtx&, cmd: CreateOrderCmd) -> kboot_models::Order, DomainError {
    let oid = kboot_ddd::entity_id_new("ord");
    let order = kboot_models::Order {
        id: oid.raw,
        customer_email: cmd.customer_email,
        amount_cents: cmd.amount_cents,
    };
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let err = tx.db.insert(order);
    if !err.is_ok() { return order, err; } // `using` 自动回滚！
    return order, kboot_orm::tx_guard_commit(tx);
}

// 接口层 — 薄异步 HTTP 控制器（严禁直连数据库！）
@Post("/v1/orders")
@Throttle(60, 60000)
@OpenApi("Create an order", "Orders")
async fn kboot_routes::create_order(ctx: const AppCtx&, req: Request&, resp: Response&) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let order, err = await kboot_ddd::dispatch_command<kboot_models::Order>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, order);
}
```

随后通过 `kboot::bootstrap_app(db)` 与基于 `task_scope()` 的并发异步服务器 `kboot::serve_app(app, db, ctx).join()` 单行启动全套运行时——自动建表、挂载 `/health` `/ready` `/metrics` `/openapi.json` `/_routes`（如需同步逃生口，使用 `@GetSync` / `@PostSync` + `kboot::serve_app_sync`）：

```k
fn main() {
    var app = kboot::configure("OrdersAPI", "0.7.0");
    let _ = app.with_db("orders.db").with_port(8000);
    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 || !kboot::bootstrap_app(db).is_ok() { exit(1); }

    let ctx = AppCtx { db: db };
    exit(kboot::serve_app(app, db, ctx).join());
}
```

## 4. 启动多进程热重载开发服务器

直接运行内置的 [`examples/orders_api`](../../examples/orders_api/main.k)，启用 2 个工作进程 + Round-Robin 开发代理 + 源码监听增量热重载：

```bash
./build/kboot dev --dir examples/orders_api --port 8000 --workers 2 --proxy 8080
```

立即测试框架开箱自带的诊断与 OpenAPI 端点：

```bash
curl http://127.0.0.1:8080/health
curl http://127.0.0.1:8080/ready
curl http://127.0.0.1:8080/openapi.json
curl http://127.0.0.1:8080/metrics
```

## 5. 下一步推荐

- 系统阅读 [KBoot 完整教材（9 章）](tutorial.md)，循序渐进掌握全栈与分布式开发。
- 运行并研读 [4 个实战示例小项目](examples.md)（`orders_api`、`taskboard_realtime`、`payout_saga`、`kpm_cluster`）。
- 按需查阅 [13 个子组件参考手册](packages/kboot.md)。
