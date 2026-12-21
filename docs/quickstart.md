# 10-Minute Quick Start

Build, run, and hot-reload your first 100% Pure-K declarative KBoot service in under 10 minutes.

## 1. Prerequisites

- **K toolchain (`k` >= 0.8.3)** installed on `PATH` (see [K Language installation](https://github.com/kense-labs/klang)).
- **SQLite3 system library** (pre-installed on macOS and most Linux distributions; `sqlite3.dll` on Windows). Zero C compiler or header SDK is needed for KBoot packages.

Clone KBoot with all 12 submodules and run the full verification gate:

```bash
git clone --recursive https://github.com/kense-labs/kboot.git
cd kboot
make all
```

`make all` verifies:
1. `make pure-k-check` — enforces `0` `.c`/`.h`/`.cpp` files under `packages/`.
2. `make lock` & `make audit` — locks and audits workspace dependencies.
3. `make test` & `make test-e2e` — runs all 13 package test suites + full-platform native multi-threaded E2E.
4. `make build-cli` — compiles `./build/kboot` with `-O3 --lto --cpu=native` and runs `./build/kboot doctor`.

## 2. Scaffold a New Service with `kboot new`

```bash
./build/kboot doctor
./build/kboot new acme-billing
cd acme-billing
```

You can also generate DDD building blocks directly inside any KBoot workspace:

```bash
./build/kboot make:aggregate billing Invoice
./build/kboot make:controller billing Invoices
./build/kboot make:job billing charge_card
./build/kboot make:workflow payout_saga
```

## 3. Write a Declarative Service in 45 Lines

One line — `import kboot.prelude;` — unlocks bare compile-time decorators (`@Table`, `@Post`, `@Get`, `@Required`, `@Email`, `@Throttle`, `@OpenApi`, `@Job`) without runtime reflection:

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

// Application Layer — CQRS Write Handler (owns `using var tx` & persistence)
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
    if !err.is_ok() { return order, err; } // `using` auto-rolls back!
    return order, kboot_orm::tx_guard_commit(tx);
}

// Interface Layer — Thin Async-First HTTP Controller (zero DB calls!)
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

And boot the entire Async-First concurrent server (`task_scope()` per-connection tasks, auto-migrated `@Table` models, `/health`, `/ready`, `/metrics`, `/openapi.json`, `/_routes`) with one call to `kboot::serve_app` (need a synchronous handler? Use `@GetSync` / `@PostSync` + `kboot::serve_app_sync`):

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

## 4. Run with Hot Reload & Multi-Worker Dev Proxy

Start the built-in `kpm`-powered development server against [`examples/orders_api`](../examples/orders_api/main.k):

```bash
./build/kboot dev --dir examples/orders_api --port 8000 --workers 2 --proxy 8080
```

Now hit the live built-in endpoints:

```bash
curl http://127.0.0.1:8080/health
curl http://127.0.0.1:8080/ready
curl http://127.0.0.1:8080/openapi.json
curl http://127.0.0.1:8080/metrics
```

## 5. Next Steps

- Work through the [Complete KBoot Textbook (9 Chapters)](tutorial.md) for a systematic deep dive.
- Explore all [4 Runnable Mini-Projects](examples.md) (`orders_api`, `taskboard_realtime`, `payout_saga`, `kpm_cluster`).
- Browse the [13 Subpackages Reference](packages/kboot.md).
