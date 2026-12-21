# Chapter 1: Mental Model, Zero Reflection & the 5 Convention Namespaces

> **Goals**: Understand why KBoot eliminates runtime reflection and DI containers, master `import kboot.prelude;` and the 5 convention namespaces, avoid the two critical K compiler rules (`root struct` ownership and trailing-block `return`), and run your first in-memory integration test.

## 1.1 Why Compile-Time Zero Reflection?

Conventional full-stack frameworks (Spring Boot, NestJS, FastAPI, Laravel) scan annotations at startup, build reflection dictionaries, synthesize SQL strings dynamically, and bind JSON at runtime. KBoot moves all of that work into K's native compile-time metaprogramming (`const for`, `decorated<...>`, `fields<T>`, `has_decorator<...>`):

| Conventional Frameworks (Runtime Reflection) | KBoot (Compile-Time Zero Reflection, 100% Pure K) | Engineering Payoff |
| :--- | :--- | :--- |
| Boot-time decorator scanning & dynamic router trees | `const for` compiles a static Prefix8 router & `/openapi.json` | 80.1M ops/s 20-route dispatch, 0 startup scan |
| Runtime ORM query assembly | `fields<T>` expands `@Table` / `@Column` bindings at compile time | Schema mismatches fail fast in `k check` |
| Heavy VM / OpenSSL / hiredis / Temporal dependencies | 13 modular subpackages in 100% Pure K (`make pure-k-check` enforces 0 C/C++) | `< 500 KB` stripped binary, zero GC pauses |

## 1.2 One-Line `import kboot.prelude;`

`packages/kboot/prelude.k` intentionally declares no namespace so applications can use bare decorators and core types (`@Get`, `@Post`, `@Table`, `@Aggregate`, `@Required`, `@Job`, `@WorkflowDef`, `Request`, `Response`, `Db`, `RateLimiter`, `UnitOfWork`, `EventCollector`, `AggregateMeta`, `Config`, `ConfigReport`, `Metrics`, `Logger`, `JwtKeyRing`, `Principal`, `WsHub`, `PresenceRegistry`, `WakeHub`, `CircuitBreaker`, `InertiaPage`):

```k
import std;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_orm;
import kboot_http;
import kboot_config;
```

> **Note (`@Patch` vs `kboot_validation::Patch<T>`)**: In `kboot.prelude`, `Patch` aliases the HTTP route decorator `kboot_http::Patch`. Always qualify the three-state partial-update enum as `kboot_validation::Patch<T>`.

## 1.3 The 5 Compile-Time Convention Namespaces

| Namespace | Decorators | Compile-Time Consumer | Runtime Effect |
| :--- | :--- | :--- | :--- |
| `kboot_models::*` | `@Table`, `@PrimaryKey`, `@Column`, `@Indexed` | `kboot_orm::auto_migrate_models` | `kboot::bootstrap_app(db)` creates all tables & indexes |
| `kboot_routes::*` | `@Get`, `@Post`, `@Put`, `@Patch`, `@Delete`, `@RequireAuth`, `@RequireRole`, `@Throttle`, `@OpenApi` | `kboot_http::dispatch_routes_guarded` + `openapi_json` | Specificity-ordered dispatch, auth/throttle guards, `/openapi.json` |
| `kboot_listeners::*` | `@EventListener("event.name")` | `kboot_ddd::uow_dispatch_listeners` | Fires matching handlers after `uow.commit()` |
| `kboot_jobs::*` | `@Job("queue", max_retries)`, `@Scheduled("cron", "name")` | `kboot_queue::run_worker_once`, `tick_scheduled_jobs` | Claims, dispatches, retries, and tracks job chains |
| `kboot_workflows::*` | `@WorkflowDef("name", version)` | `kboot_workflow::dispatch_workflow` | Resumes memoized durable workflows across restarts |

## 1.4 Two K Language Rules Every KBoot Engineer Must Know

### Rule 1: `root struct` Values Cannot Be Nested or Returned by Value

Types owning internal dynamic arenas or open-addressed tables (`Request`, `Response`, `Config`, `ConfigReport`, `Metrics`, `ValidationBag`, `JwtKeyRing`, `InertiaPage`, `WsHub`, `PresenceRegistry`, `WakeHub`, `UnitOfWork`, `EventCollector`, `RateLimiter`, `QueryBuilder`) are `root struct`s:
- **Never** embed a `root struct` inside another `struct` (e.g. `struct AppCtx { metrics: Metrics }` fails to compile).
- **Never** return a `root struct` by value from a helper function. Pass it by mutable reference (`req: Request&`) instead!

### Rule 2: Never Use `return` Inside a Trailing Block

In K, `return` inside a trailing block (`db.transaction() { ... }`, `db.with_lock(...) { ... }`, `cb.call(now) { ... }`, `wf_step(...) { out => ... }`) returns from the **enclosing function**, bypassing commit/rollback or unlock cleanup! Always return the final expression:

```k
let tx_err = db.transaction() {
    db.insert(order).and_then() { enqueue_receipt(db, order) }
};
```

## 1.5 Your First Runnable KBoot Service & In-Memory Test

```k
@Table("notes")
struct kboot_models::Note {
    @PrimaryKey @Column("id", "TEXT", false) id: u8[..63] = "",
    @Column("body", "TEXT", false) body: u8[..255] = "",
}

struct AppCtx { db: Db }

@Query("notes.count")
struct CountNotesQuery {}

@QueryHandler("notes.count")
async fn kboot_queries::ask(ctx: const AppCtx&, q: CountNotesQuery) -> i64, DomainError {
    let _ = q;
    return kboot_orm::count_models<kboot_models::Note>(ctx.db);
}

@Get("/v1/ping")
@OpenApi("Ping with note count", "System")
async fn kboot_routes::ping(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let _ = req;
    let total, err = await kboot_ddd::dispatch_query<i64>(ctx, CountNotesQuery {});
    if !err.is_ok() { let _ = resp.error(err); return; }
    var out: u8[>..] = [];
    format(out, "{\"pong\":true,\"notes\":", total, "}");
    let _ = resp.json(200, out[..]);
}
```

Test it in milliseconds without binding a socket using `kboot::handle_app_request`:

```k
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

## 1.6 Exercises

1. Scaffold a fresh project with `./build/kboot new hello_kboot` and inspect `/openapi.json` and `/readyz`.
2. Add an `@Indexed @Column("tag", "TEXT", false) tag: u8[..31] = "general"` field to `Note` and inspect `kboot_orm::create_indexes_sql<kboot_models::Note>`.

- Next: [Chapter 2 · HTTP Routes, Auth & Validation](ch02-http-validation.html)
- Reference: [kboot Core & Prelude](../packages/kboot.html) · [Lifecycle & Shutdown](../packages/kboot-lifecycle.html)
