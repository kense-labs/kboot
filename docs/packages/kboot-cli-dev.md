# `kboot-cli`: `kboot.dev.kcl` Topology, Hot Reload & Built-In Round-Robin Proxy

> **Source**: `packages/kboot-cli/kboot_cli.k` (L329–L2107) · **E2E**: `make test-dev-server`  
> **Role**: Declarative multi-service, multi-worker local cluster orchestrator with scoped incremental rebuilds, atomic binary swap, built-in HTTP/1.1 Round-Robin reverse proxy, and unified process management.

## 1. Declarative Topology (`kboot.dev.kcl`)

```kcl
service "ledger" {
    entry = "ledger_svc.k"
    port = 19100
    workers = 3
    prefix = "/ledger"
    env = { DB_PATH = "/tmp/kpm_mesh.db" }
}

service "gateway" {
    entry = "gateway_svc.k"
    port = 19200
    workers = 2
    prefix = "/v1"
    env = { DB_PATH = "/tmp/kpm_mesh.db", UPSTREAM = "ledger" }
}
```

## 2. Dev Server & Cluster Management Commands

| Command / Flag | Behavior |
| :--- | :--- |
| `kboot dev --dir <d> [--port P] [--workers N]` | Parallel-builds and launches supervised `kpm` cluster with hot reload |
| `--proxy <port> --proxy-service <svc>` | Runs built-in Pure-K Round-Robin HTTP/1.1 proxy (strict `Content-Length` + chunked framing) |
| `--logs` / `--no-watch` / `--once` | Stream aggregated worker logs / disable watcher / CI smoke-exit after ready |
| `kboot dev:status [--json]` | Prints live PIDs, ports, health, and restart counters |
| `kboot dev:logs [target] [--tail N] [-f]` | Tail or follow worker logs |
| `kboot dev:restart` / `kboot dev:stop` | Rolling restart or graceful stop |

Scoped FNV-1a fingerprinting (`compute_scoped_fingerprints`) recompiles only the affected service on save and atomically swaps binaries so syntax errors never take down running healthy workers.

- Previous: [7 make:* Generators](kboot-cli-generators.html) · Textbook: [Chapter 9](../tutorial/ch09-mesh-cluster.html)
