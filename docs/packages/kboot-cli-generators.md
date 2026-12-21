# `kboot-cli`: 7 `make:*` DDD Code Generators

> **Source**: `packages/kboot-cli/kboot_cli.k` (L53–L220) · `packages/kboot-cli/main.k` (L79–L150)  
> **Role**: Generates idiomatic Pure-K components aligned with the 5 compile-time convention namespaces (with strict input sanitization via `cli_is_valid_ident` and `cli_is_valid_version_id`).

## 1. Generator Command Reference

| Command | Library Function | Generated Convention Target |
| :--- | :--- | :--- |
| `kboot make:aggregate <ctx> <Name>` | `gen_aggregate_code` | `@Aggregate` + `AggregateMeta` + domain event template |
| `kboot make:model <Name> <table>` | `gen_model_code` | `kboot_models::<Name>` with `@Table` / `@PrimaryKey` / `@Column` |
| `kboot make:controller <name> [prefix]` | `gen_controller_code` | `kboot_routes::*` with `@Get` / `@Post` / `@RequireAuth` / `@OpenApi` |
| `kboot make:listener <event> <fn_name>` | `gen_listener_code` | `kboot_listeners::<fn_name>` with `@EventListener` |
| `kboot make:migration <ver> <name>` | `gen_migration_code` | Checksummed `run_migration_checked` Up/Down skeleton |
| `kboot make:job <queue> <fn_name>` | `gen_job_code` | `kboot_jobs::<fn_name>` with `@Job` |
| `kboot make:workflow <domain.flow>` | `gen_workflow_code` | `kboot_workflows::<fn_name>` with `@WorkflowDef`, `wf_step` & compensation |

- Previous: [doctor & new Scaffolding](kboot-cli.html) · Next: [kboot.dev.kcl & Hot Reload](kboot-cli-dev.html)
