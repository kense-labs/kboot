# `kboot`: Production Deployment, Scaling & Troubleshooting

> **Focus**: Shipping `< 500 KB` stripped native binaries, choosing multi-threaded Reactor vs `kpm` multi-process scaling, securing reverse proxies, switching SQLite WAL to PostgreSQL, and diagnosing live incidents.

## 1. Native Production Build

```bash
k build main.k -O3 --lto --cpu=native -o build/orders_api
strip build/orders_api
```

## 2. Scaling Modes: Multi-Threaded vs Multi-Process

| Mode | Configuration | Best For | Shared State Strategy |
| :--- | :--- | :--- | :--- |
| **Multi-Threaded Reactor** | `app.with_workers(4)` | Single-node throughput, shared in-memory `WsHub` / `PresenceRegistry` / `RateLimiter` | Direct shared memory inside one OS process |
| **Multi-Process (`kpm` / K8s)** | `kboot.dev.kcl` `workers = 3` or replicas | Fault isolation, rolling upgrades, multi-host scaling | SQLite WAL (single host) or PostgreSQL v3 + `RedisClient` Pub/Sub |

## 3. Reverse Proxy & Security Hardening

```k
let _ = app
    .with_host("127.0.0.1")      // Bind loopback behind Nginx/Caddy/Envoy
    .with_port(8000)
    .with_trust_proxy(true)      // ONLY enable when a trusted proxy overwrites X-Forwarded-For
    .with_keepalive(true, 15000, 1000)
    .with_cors("https://app.kense.ai")
    .apply_config(cfg);
```

## 4. Production Delivery Kit & KAct Local CI

Ready-to-ship enterprise assets live under `deploy/` and `.github/workflows/ci.yml`:

- **Container & K8s**: `deploy/Dockerfile` (multi-stage distroless ~10 MB, non-root UID `65532`) and `deploy/k8s/deployment.yaml` (`/health`, `/ready` with `@HealthCheck`, `preStop` drain).
- **Edge HTTP/2 & Compression**: `deploy/nginx/kboot-edge.conf` terminates TLS 1.3, HTTP/2, and gzip while keeping persistent HTTP/1.1 Keep-Alive + W3C `traceparent` to KBoot workers (`KBOOT_KEEPALIVE_*` env-configurable).
- **Observability & Alerts**: `deploy/monitoring/prometheus-alerts.yml` covering pool exhaustion, dirty RLS evictions, P99 latency, and readiness probes.
- **Local KAct CI & Fuzzing**: Run the full CI pipeline locally with `make ci-kact` (`kact --strict -W .github/workflows/ci.yml -P self-hosted=-self-hosted --bind`), executing `kboot audit`, all 13 package tests, 4 examples, adversarial protocol fuzzing (`make test-fuzz`), 28 TLA+ proofs, 5-process `kpm` race storms, `kboot dev` E2E, and 168-page docs verification.

## 5. Production Release Checklist & Incident Playbook

- **Pre-release gates**: `make ci-kact` (or `make all && ./build/kboot audit && make verify && make test-kpm-race && make test-dev-server`).
- **`/readyz` returns `503`**: verify SQLite volume permissions/disk space or PostgreSQL `DATABASE_URL` credentials.
- **Unexpected `429` bursts**: confirm `with_trust_proxy(true)` is enabled behind your proxy so all users don't share the `127.0.0.1` rate-limit bucket.
- **`409 Conflict` spikes**: expected optimistic concurrency protection (`db_cas_version`); clients should reload the latest version and retry.
- **Jobs stuck in `running`**: wait for `lease_ms` expiry so `maintenance_tick` reclaims crashed worker leases automatically.

- Previous: [Lifecycle & Shutdown](kboot-lifecycle.html) · See also: [Verification](../verification.html) · [Benchmarks](../benchmarks.html)
