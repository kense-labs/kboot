# `kboot-cli`: `kboot doctor` Diagnostics & `kboot new` Project Scaffolding

> **Package**: `packages/kboot-cli/` (`kboot_cli.k` 2,107 LOC + `main.k` 338 LOC, 100% Pure K)  
> **Build**: `make build-cli` produces native binary `build/kboot` and runs `./build/kboot doctor`.

## 1. Environment Health Check & Project Scaffolding

- **`./build/kboot doctor`** (`kboot_cli::run_doctor`): Verifies `kboot_ddd`, native SQLite WAL + outbox tables, `k` compiler binary (`find_k_bin`), `kpm` supervisor (`find_kpm_bin`), and CLI readiness in `< 50 ms`.
- **`./build/kboot dev:install-kpm`**: Builds/installs the `kpm` multi-process supervisor automatically if missing.
- **`./build/kboot new <name> [dir]`** (`kboot_cli::scaffold_project`): Validates identifier safety (`cli_is_valid_ident` / `cli_is_safe_str_arg`) and scaffolds `k.kcl`, `main.k` (`import kboot.prelude;`), and `.env.example`.

```bash
make build-cli
./build/kboot new acme_billing
cd acme_billing && k lock && k check main.k
```

- Next: [7 make:* DDD Generators](kboot-cli-generators.html) · [kboot.dev.kcl & Hot Reload](kboot-cli-dev.html)
