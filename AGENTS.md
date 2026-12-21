# KBoot Contributor & Coding Agent Guidelines

Follow these non-negotiable invariants when extending KBoot or building KBoot applications:

1. **100% Pure K Only**: Never add `.c`, `.h`, or `.cpp` files under `packages/`. Always verify with `make pure-k-check`. Use K's native `extern "<lib>"` dynamic bindings only when wrapping an external system library (such as SQLite3).
2. **Strict Acyclic Layering**: Keep `k.kcl` workspace dependencies acyclic. `kboot-ddd` and `kboot-config` sit at the bottom with zero internal KBoot dependencies.
3. **K Memory & Value Ergonomics**:
   - Prefer `root struct` for top-level owned containers holding multiple resizable fields (`T[>..<]`, `u8[>..]`).
   - Use flat fixed-capacity `u8[..N]` fields for structs stored inside arrays or passed by value across module boundaries.
   - Pass small value structs (`DomainError`, `SpecResult`, `Principal`, `ClaimedJob`) by value so call sites compose identically under both TCC JIT (`k test`) and Clang AOT (`k build`).
   - Use high-level `std::net` primitives (`net::listen_tcp`, `net::accept`, `net::poll_read`, `net::read_some`, `net::write_all`, `net::close`) rather than raw OS fd arithmetic so code remains 100% portable across macOS, Linux, and Windows.
4. **Domain & Consistency Discipline**: Never mutate aggregate state without enforcing domain invariants and staging domain events through `kboot_ddd::UnitOfWork` + `kboot_orm::flush_uow_outbox`. Thin HTTP controllers (`kboot_routes::*`) MUST dispatch `@Command`/`@Query` handlers instead of touching `ctx.db` directly, and NEVER write dummy `await yield_now();` in handlers.
5. **Industry-Standard Naming Conventions (Enforced by `kboot audit`)**:
   - **Types / Structs / Decorators**: `PascalCase` (`Order`, `CreateOrderCmd`, `GetOrderQuery`, `@Command`, `@HealthCheck`).
   - **Functions / Methods / Fields / Variables / Namespaces**: `snake_case` (`kboot_listeners::on_invoice_paid`, `kboot_jobs::send_receipt`, `customer_email`, `namespace billing;`).
   - **Constants**: `SCREAMING_SNAKE_CASE` (`LOG_INFO`, `ASYNC_MAX_KEEPALIVE_REQS`).
   - **Async-First Decorators & APIs**: Primary forms are async without prefix (`@Get`, `@CommandHandler`, `@HealthCheck`); synchronous escape hatches MUST end with `*Sync` / `*_sync` (`@GetSync`, `@CommandHandlerSync`, `@HealthCheckSync`).
   - **Logical Message & Runtime Identifiers**: Strictly lowercase `dotted.snake_case` (`<bounded_context>.<action>`):
     - `@Command` / `@CommandHandler`: imperative verb (`"orders.create"`, `"payouts.deliver_decision"` — **never** PascalCase `"CreateOrder"`).
     - `@Query` / `@QueryHandler`: read action (`"orders.list"`, `"orders.get"`, `"boards.show"` — **never** `"ListOrders"`).
     - `@DomainEventMeta` / `@EventListener`: past tense (`"orders.created"`, `"invoice.paid"`).
     - `@WorkflowDef`, `@Traced`, `@HealthCheck`, `@Job`, `@BoundedContext`, `@Table`, `@Column`, `@Service`: lowercase (`"payout.disburse"`, `"billing.compute_tax"`, `"upstream"`, `"default"`, `"orders"`, `"payout-saga"`).
   - **Aggregate Metadata**: `@Aggregate("<PascalCaseType>", "<snake_case_context>")` (e.g., `@Aggregate("Order", "billing")`).
   - **Wire & Env Boundaries**: JSON `@JsonName("customerEmail")` uses `camelCase` while K fields stay `snake_case`; `@ConfigProps("DB")` / `@ConfigKey("CUSTOM_DB_NAME")` use `SCREAMING_SNAKE_CASE`; HTTP routes use lowercase plural `kebab-case` (`/v1/orders/{id}`).
6. **Formal Verification Anchor Hygiene**: If you modify concurrency-sensitive lines in `kboot-auth`, `kboot-config`, `kboot-http`, `kboot-orm`, `kboot-realtime`, `kboot-queue`, `kboot-workflow`, or `kboot-mesh`, re-run `make verify` to confirm all **33 TLA+ specs** (`anchors.sh` + TLC 2.19) pass fail-closed.
7. **Full Verification Gate (Local KAct CI)**: Before committing changes, run the full local CI pipeline from the `kboot/` root:
   ```bash
   make ci-kact
   ```
   (Or run `make all && ./build/kboot audit && make verify && make test-kpm-race && make test-dev-server` sequentially—not in parallel—as `test-kpm-race` and `test-dev-server` share local test ports `19100..19290`.)
