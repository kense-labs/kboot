# `kboot-cli`：7 个 `make:*` DDD 代码生成器详解

> **源码位置**：`packages/kboot-cli/kboot_cli.k`（L53–L220）· `packages/kboot-cli/main.k`（L79–L150）  
> **核心职责**：按 KBoot 5 大约定命名空间与纯 K 最佳实践，一键生成零样板代码（自动通过 `cli_is_valid_ident` / `cli_is_valid_version_id` 拒绝非法符号注入）。

## 1. 7 个 `make:*` 命令速查表

| CLI 命令 | 底层生成函数 | 生成的约定命名空间与装饰器 | 典型用法 |
| :--- | :--- | :--- | :--- |
| `kboot make:aggregate <ctx> <Name>` | `gen_aggregate_code` | `@Aggregate` + `AggregateMeta` + 领域事件载荷模板 | `./build/kboot make:aggregate billing Invoice` |
| `kboot make:model <Name> <table>` | `gen_model_code` | `kboot_models::<Name>` + `@Table` / `@PrimaryKey` / `@Column` | `./build/kboot make:model Invoice invoices` |
| `kboot make:controller <name> [prefix]` | `gen_controller_code` | `kboot_routes::*` + `@Get`/`@Post`/`@RequireAuth`/`@OpenApi` | `./build/kboot make:controller invoices /v1/invoices` |
| `kboot make:listener <event> <fn_name>` | `gen_listener_code` | `kboot_listeners::<fn_name>` + `@EventListener("<event>")` | `./build/kboot make:listener invoice.paid on_invoice_paid` |
| `kboot make:migration <ver> <name>` | `gen_migration_code` | `run_migration_checked` Up/Down SQL 迁移函数 | `./build/kboot make:migration 20260401_001 add_invoices` |
| `kboot make:job <queue> <fn_name>` | `gen_job_code` | `kboot_jobs::<fn_name>` + `@Job("<queue>", 3)` | `./build/kboot make:job billing send_invoice_email` |
| `kboot make:workflow <domain.flow>` | `gen_workflow_code` | `kboot_workflows::<fn_name>` + `@WorkflowDef` + `wf_step` + 补偿骨架 | `./build/kboot make:workflow billing.refund_saga` |

## 2. 生成代码安全与规范保证

- **严格标识符校验**：所有 `<Name>`、`<table>`、`<queue>` 经 `cli_is_valid_ident` 验证（仅限 `[A-Za-z_][A-Za-z0-9_]*`），`<ver>` 经 `cli_is_valid_version_id` 验证，路径与事件名经 `cli_is_safe_str_arg` 拒绝换行、引号与反斜杠注入。
- **零反射即插即用**：生成出的结构体和函数直接落入 `kboot_models::` / `kboot_routes::` / `kboot_listeners::` / `kboot_jobs::` / `kboot_workflows::`，只要被 `main.k` `import`，下一次 `k check` / `k build` 自动生效，无需手工修改任何中央注册表文件！

## 3. 完整业务垂直切片脚手架流

```bash
# 10 秒生成“发票”垂直切片全部骨架：聚合 + ORM 模型 + 控制器 + 事件监听 + 邮件任务 + 迁移
./build/kboot make:aggregate billing Invoice
./build/kboot make:model Invoice invoices
./build/kboot make:controller invoices /v1/invoices
./build/kboot make:listener invoice.paid notify_accounting
./build/kboot make:job billing send_invoice_pdf
./build/kboot make:migration 20260401_001 create_invoices
```

- 上一篇：[kboot-cli · doctor 诊断与 new 脚手架](kboot-cli.html)
- 下一篇：[kboot-cli · kboot.dev.kcl 与多进程热重载编排](kboot-cli-dev.html)
