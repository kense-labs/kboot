# 5 Runnable Mini-Projects (100% Coverage of All 13 Subpackages)

KBoot ships with **4 standalone Pure-K mini-projects** plus **1 live 5-process OS-level microservices cluster**, collectively exercising all 13 subpackages and continuously verified by `make test-examples` and `make test-kpm-race`.

| # | Directory | Focus | Subpackages Exercised | Test Command | Highlighted Source |
| :-: | :--- | :--- | :--- | :--- | :--- |
| 1 | `examples/orders_api/` | Declarative DDD Orders API | `kboot` · `kboot-ddd` · `kboot-config` · `kboot-auth` · `kboot-validation` · `kboot-http` · `kboot-orm` · `kboot-queue` | `cd examples/orders_api && k test --locked` | [main.k](../examples/orders_api/main.k.html) · [test](../examples/orders_api/tests/test_orders_api.k.html) |
| 2 | `examples/taskboard_realtime/` | Realtime Collaborative Taskboard | `kboot-realtime` · `kboot-inertia` · `kboot-ddd` · `kboot-orm` · `kboot-validation` · `kboot-http` | `cd examples/taskboard_realtime && k test --locked` | [main.k](../examples/taskboard_realtime/main.k.html) · [test](../examples/taskboard_realtime/tests/test_taskboard.k.html) |
| 3 | `examples/payout_saga/` | Payout Workflow, Chains & Mesh | `kboot-workflow` · `kboot-queue` · `kboot-mesh` · `kboot-auth` · `kboot-orm` | `cd examples/payout_saga && k test --locked` | [main.k](../examples/payout_saga/main.k.html) · [test](../examples/payout_saga/tests/test_payout_saga.k.html) |
| 4 | `examples/saas_console/` | SaaS Admin Control Plane | `kboot-config` · `kboot-auth` · `kboot-validation` · `kboot-orm` · `kboot-inertia` · `kboot-http` | `cd examples/saas_console && k test --locked` | [main.k](../examples/saas_console/main.k.html) · [test](../examples/saas_console/tests/test_saas_console.k.html) |
| 5 | `tests/kpm_cluster/` | Live 5-Process Cluster (3×ledger + 2×gateway) | `kboot-mesh` · `kboot-cli` · `kboot-orm` · `kboot-http` · `TLA+` | `make test-kpm-race` | [ledger_svc.k](../tests/kpm_cluster/ledger_svc.k.html) · [gateway_svc.k](../tests/kpm_cluster/gateway_svc.k.html) · [kboot.dev.kcl](../tests/kpm_cluster/kboot.dev.kcl.html) |

```bash
# Run all 4 standalone mini-project checks & integration test suites
make test-examples
```
