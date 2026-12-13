# KBoot Contributor & Coding Agent Guidelines

Follow these non-negotiable invariants when extending KBoot or building KBoot applications:

1. **100% Pure K Only**: Never add `.c`, `.h`, or `.cpp` files under `packages/`. Always verify with `make pure-k-check`. Use K's native `extern "<lib>"` dynamic bindings only when wrapping an external system library (such as SQLite3).
2. **Strict Acyclic Layering**: Keep `k.kcl` workspace dependencies acyclic. `kboot-ddd` and `kboot-config` sit at the bottom with zero internal KBoot dependencies.
3. **K Memory & Value Ergonomics**:
   - Prefer `root struct` for top-level owned containers holding multiple resizable fields (`T[>..<]`, `u8[>..]`).
   - Use flat fixed-capacity `u8[..N]` fields for structs stored inside arrays or passed by value across module boundaries.
   - Pass small value structs (`DomainError`, `SpecResult`, `Principal`, `ClaimedJob`) by value so call sites compose identically under both TCC JIT (`k test`) and Clang AOT (`k build`).
   - Use high-level `std::net` primitives (`net::listen_tcp`, `net::accept`, `net::poll_read`, `net::read_some`, `net::write_all`, `net::close`) rather than raw OS fd arithmetic so code remains 100% portable across macOS, Linux, and Windows.
4. **Domain & Consistency Discipline**: Never mutate aggregate state without enforcing domain invariants and staging domain events through `kboot_ddd::UnitOfWork` + `kboot_orm::flush_uow_outbox`.
5. **Formal Verification Anchor Hygiene**: If you modify concurrency-sensitive lines in `kboot-orm`, `kboot-queue`, `kboot-workflow`, or `kboot-mesh`, re-run `make verify` to confirm all 8 TLA+ specs (`anchors.sh` + TLC 2.19) pass fail-closed.
6. **Full Verification Gate**: Before committing changes, run sequentially from the `kboot/` root:
   ```bash
   make all && make verify && make test-kpm-race && make test-dev-server
   ```
   (Run `test-kpm-race` and `test-dev-server` sequentially—not in parallel—as both bind local test ports `19100..19290`.)
