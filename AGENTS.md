# KBoot Coding Agent Guidelines

Mirroring Laravel for Rust's AI-first ergonomics, follow these invariants when extending KBoot or building KBoot apps:

1. Keep `k.kcl` workspace dependencies acyclic and strictly layered: `kboot-ddd` sits at the bottom with zero internal dependencies.
2. Prefer `root struct` for top-level owned containers with multiple resizable fields (`T[>..<]`, `u8[>..]`), and flat `u8[..N]` fields for structs stored inside arrays or passed by value across boundaries.
3. Pass small value structs (`DomainError`, `SpecResult`, `Principal`, `ClaimedJob`) by value so call sites compose cleanly under both TCC JIT (`k test`) and Clang AOT (`k build`).
4. Never mutate domain state without recording invariants & staging domain events through `kboot_ddd::UnitOfWork` + `kboot_orm::flush_uow_outbox`.
5. Run `k lock && k audit && make test` from the `kboot/` root after every workspace change.
