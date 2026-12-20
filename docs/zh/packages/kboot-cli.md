# `kboot-cli`：`kboot doctor` 环境诊断与 `kboot new` 项目脚手架

> **所属子包**：`packages/kboot-cli/`（`kboot_cli.k` 2,107 行 + `main.k` 338 行，100% Pure K，基于 `kcli` 解析命令行参数）  
> **构建命令**：`make build-cli`（产出原生单二进制 `build/kboot` 并自动执行 `./build/kboot doctor`）

## 1. 一键构建与环境体检：`kboot doctor`

`./build/kboot doctor`（内部调用 `kboot_cli::run_doctor`）在启动开发前 50ms 内一次性验证 5 项基础设施：
1. `kboot_ddd` 领域内核与追踪 ID 生成可用
2. `kboot_orm` 原生 SQLite3 WAL + 框架外箱表可正常打开并初始化
3. `k` 编译器路径定位（`kboot_cli::find_k_bin`）
4. `kpm` 多进程守护器路径定位（`kboot_cli::find_kpm_bin`；缺失时可运行 `./build/kboot dev:install-kpm` 自动编译安装）
5. `kboot_cli` 工具链就绪状态

```bash
make build-cli
# [  ok] kboot_ddd kernel
# [  ok] kboot_orm native SQLite3 WAL + outbox tables
# [  ok] k compiler (/Users/roylin/.local/bin/k)
# [  ok] kpm dev supervisor (.../build/kpm-prefix/bin/kpm)
# [  ok] kboot_cli ready
```

## 2. 一键初始化新项目：`kboot new <name> [dir]`

`kboot_cli::scaffold_project(dir, app_name, out)` 会安全校验合法标识符（`cli_is_valid_ident` / `cli_is_safe_str_arg`，拒绝路径穿越与非法字符），自动生成标准 KBoot 工程骨架：

```bash
./build/kboot new acme_billing
cd acme_billing
k lock && k check main.k
```

生成的目录包含：
- `k.kcl`：声明 KBoot 依赖与 `edition = "2026"`、`toolchain >= 0.8.3`
- `main.k`：已配好 `import kboot.prelude;`、`AppSettings`、`bootstrap_app` 与 `serve_app` 的可运行入口
- `.env.example`：推荐 12-Factor 环境变量模板（含 `PORT`、`DB_PATH`、`JWT_SECRET`）

## 3. 核心库函数参考

| 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `render_help` | `render_help(out&)` | 渲染完整子命令与参数帮助文档 |
| `run_doctor` | `run_doctor(out&) -> bool` | 执行 5 项工具链与运行环境自检 |
| `scaffold_project` | `scaffold_project(dir, app_name, out&) -> bool` | 生成完整可编译 KBoot 项目骨架 |
| `install_kpm_tool` | `install_kpm_tool(prefix_in) -> i32` | 自动从本地兄弟目录或发布源安装 `kpm` 多进程管理器 |
| `cli_is_valid_ident` / `cli_is_safe_str_arg` / `cli_is_valid_version_id` | 输入安全校验函数 | 防止生成器输入引发代码注入或目录逃逸 |

- 下一篇：[kboot-cli · 7 个 make:* DDD 代码生成器](kboot-cli-generators.html) · [kboot-cli · kboot.dev.kcl 与多进程热重载](kboot-cli-dev.html)
- 教材配套：[第 9 章 · 微服务网格与 5 进程集群](../tutorial/ch09-mesh-cluster.html)
