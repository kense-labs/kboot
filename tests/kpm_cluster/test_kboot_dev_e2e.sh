#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
KBOOT_BIN="$ROOT_DIR/build/kboot"
CLUSTER_DIR="$ROOT_DIR/tests/kpm_cluster"
ORDERS_DIR="$ROOT_DIR/examples/orders_api"
GW_ORIG=""

if [ ! -x "$KBOOT_BIN" ]; then
    echo "ERROR: $KBOOT_BIN not built. Run 'make build-cli' first."
    exit 1
fi

cleanup() {
    if [ -n "${GW_BACKUP:-}" ] && [ -f "$GW_BACKUP" ]; then
        cp "$GW_BACKUP" "$CLUSTER_DIR/gateway_svc.k"
        rm -f "$GW_BACKUP"
    fi
    if [ -n "${CFG_BACKUP:-}" ] && [ -f "$CFG_BACKUP" ]; then
        cp "$CFG_BACKUP" "$CLUSTER_DIR/kboot.dev.kcl"
        rm -f "$CFG_BACKUP"
    fi
    "$KBOOT_BIN" dev:stop --dir "$CLUSTER_DIR" >/dev/null 2>&1 || true
    "$KBOOT_BIN" dev:stop --dir "$ORDERS_DIR" >/dev/null 2>&1 || true
    rm -rf "$CLUSTER_DIR/.kboot" "$ORDERS_DIR/.kboot" "$ORDERS_DIR/orders.db"* "$ORDERS_DIR/_watch_probe.k"
}
trap cleanup EXIT

echo "=== [1/4] kboot doctor ==="
"$KBOOT_BIN" doctor

echo "=== [2/4] Mode A: Multi-service kboot dev (parallel build + TCP [READY] banner + dev:status) ==="
"$KBOOT_BIN" dev --dir "$CLUSTER_DIR" --once | tee /tmp/kboot-dev-modea.log
grep -q '\[READY\]' /tmp/kboot-dev-modea.log

PS_OUT="$("$KBOOT_BIN" dev:ps --dir "$CLUSTER_DIR")"
RUNNING="$(printf '%s\n' "$PS_OUT" | grep -c 'RUNNING' || true)"
if [ "$RUNNING" -ne 5 ]; then
    echo "ERROR: Expected 5 RUNNING workers from kboot dev, got $RUNNING"
    exit 1
fi

"$KBOOT_BIN" dev:status --dir "$CLUSTER_DIR" --json | grep -q '"workers"'

curl -fsS -X POST "http://127.0.0.1:19100/v1/accounts/seed" \
    -H "Content-Type: application/json" -d '{"id":"dev_acc","balance_cents":5000}' >/dev/null
RESP="$(curl -fsS -X POST "http://127.0.0.1:19200/v1/proxy/debit/dev_acc" \
    -H "Content-Type: application/json" -d '{"amount_cents":300}')"
echo "Cross-service RPC via kboot dev gateway->ledger: $RESP"
echo "$RESP" | grep -q '"balance_cents":4700'

"$KBOOT_BIN" dev:logs --dir "$CLUSTER_DIR" ledger --tail 5 | head -n 5
"$KBOOT_BIN" dev:restart --dir "$CLUSTER_DIR" gateway
"$KBOOT_BIN" dev:stop --dir "$CLUSTER_DIR"
rm -f /tmp/kboot-dev-modea.log
echo "Mode A PASS!"

echo "=== [3/4] Mode B: Per-service selective hot-reload + --logs + --proxy Round-Robin LB + live kboot.dev.kcl scale-up ==="
GW_BACKUP="$(mktemp /tmp/gw-orig.XXXXXX)"
CFG_BACKUP="$(mktemp /tmp/cfg-orig.XXXXXX)"
cp "$CLUSTER_DIR/gateway_svc.k" "$GW_BACKUP"
cp "$CLUSTER_DIR/kboot.dev.kcl" "$CFG_BACKUP"
SEL_LOG="$(mktemp /tmp/kboot-dev-selective.XXXXXX)"
"$KBOOT_BIN" dev --dir "$CLUSTER_DIR" --logs --proxy 19290 --proxy-service ledger > "$SEL_LOG" 2>&1 &
SEL_PID=$!

ok=0
for _ in $(seq 1 80); do
    if grep -q "per-service selective hot reload" "$SEL_LOG" 2>/dev/null; then
        ok=1; break
    fi
    sleep 0.1
done
if [ "$ok" -ne 1 ]; then
    echo "ERROR: selective multi-service dev server did not start watching"
    cat "$SEL_LOG"
    kill "$SEL_PID" 2>/dev/null || true
    exit 1
fi

# Verify built-in --proxy Round-Robin load balancer hits all 3 ledger OS processes via single :19290 URL!
PROXY_HITS=""
for _ in 1 2 3 4 5 6; do
    R="$(curl -fsS "http://127.0.0.1:19290/v1/stats")"
    PROXY_HITS="$PROXY_HITS $R"
done
for inst in ledger-0 ledger-1 ledger-2; do
    if ! printf '%s' "$PROXY_HITS" | grep -q "\"$inst\""; then
        echo "ERROR: --proxy :19290 did not Round-Robin to $inst! hits=$PROXY_HITS"
        kill "$SEL_PID" 2>/dev/null || true
        exit 1
    fi
done
echo "Built-in --proxy Round-Robin LB PASS: single :19290 URL balanced across ledger-0, ledger-1 & ledger-2!"

# Verify standalone `dev:logs -f` live follow + SIGTERM
FOLLOW_LOG="$(mktemp /tmp/kboot-dev-follow.XXXXXX)"
"$KBOOT_BIN" dev:logs --dir "$CLUSTER_DIR" ledger --tail 2 -f > "$FOLLOW_LOG" 2>&1 &
FOLLOW_PID=$!
sleep 0.3
"$KBOOT_BIN" dev:restart --dir "$CLUSTER_DIR" ledger >/dev/null
f_ok=0
for _ in $(seq 1 40); do
    if grep -q '\[ledger-0\]' "$FOLLOW_LOG" 2>/dev/null; then
        f_ok=1; break
    fi
    sleep 0.1
done
kill -TERM "$FOLLOW_PID" 2>/dev/null || true
wait "$FOLLOW_PID" 2>/dev/null || true
if [ "$f_ok" -ne 1 ]; then
    echo "ERROR: dev:logs -f did not capture live restarted [ledger-0] line!"
    cat "$FOLLOW_LOG"
    kill "$SEL_PID" 2>/dev/null || true
    exit 1
fi
rm -f "$FOLLOW_LOG"
echo "Standalone dev:logs -f live follow PASS!"

# Verify --logs multiplexed worker log streaming captured [ledger-0]
log_ok=0
for _ in $(seq 1 30); do
    if grep -q '\[ledger-0\]' "$SEL_LOG" 2>/dev/null; then
        log_ok=1; break
    fi
    sleep 0.1
done
if [ "$log_ok" -ne 1 ]; then
    echo "ERROR: --logs multiplexed stream did not emit [ledger-0] lines"
    cat "$SEL_LOG"
    kill "$SEL_PID" 2>/dev/null || true
    exit 1
fi
echo "Multiplexed --logs stream PASS: captured [ledger-0] live worker logs!"

# Edit ONLY gateway_svc.k -> selective reload
printf '\n// selective reload probe\n' >> "$CLUSTER_DIR/gateway_svc.k"
reloaded=0
for _ in $(seq 1 80); do
    if grep -q 'Reloading `gateway`' "$SEL_LOG" 2>/dev/null; then
        reloaded=1; break
    fi
    sleep 0.1
done
if [ "$reloaded" -ne 1 ]; then
    echo "ERROR: selective reload of gateway did not trigger!"
    cat "$SEL_LOG"
    kill "$SEL_PID" 2>/dev/null || true
    exit 1
fi
if grep -q 'Reloading `ledger`' "$SEL_LOG" 2>/dev/null; then
    echo "ERROR: ledger was unnecessarily reloaded when only gateway_svc.k changed!"
    cat "$SEL_LOG"
    kill "$SEL_PID" 2>/dev/null || true
    exit 1
fi
echo "Selective reload PASS: gateway reloaded while ledger-0..2 remained 100% untouched!"

# Live topology reload: scale gateway numprocs 2 -> 3 in kboot.dev.kcl without stopping kboot dev!
sed 's/numprocs = 2/numprocs = 3/' "$CFG_BACKUP" > "$CLUSTER_DIR/kboot.dev.kcl"
scaled=0
for _ in $(seq 1 100); do
    if grep -q "Topology config changed" "$SEL_LOG" 2>/dev/null && curl -fsS "http://127.0.0.1:19202/health" >/dev/null 2>&1; then
        scaled=1; break
    fi
    sleep 0.1
done
if [ "$scaled" -ne 1 ]; then
    echo "ERROR: live kboot.dev.kcl topology scale-up to gateway-2 (:19202) did not succeed!"
    cat "$SEL_LOG"
    kill "$SEL_PID" 2>/dev/null || true
    exit 1
fi
echo "Live topology hot-reload PASS: kboot.dev.kcl scaled gateway 2 -> 3 workers (:19202 healthy)!"

kill -TERM "$SEL_PID"
wait "$SEL_PID" || true
cp "$GW_BACKUP" "$CLUSTER_DIR/gateway_svc.k"
cp "$CFG_BACKUP" "$CLUSTER_DIR/kboot.dev.kcl"
rm -f "$GW_BACKUP" "$CFG_BACKUP" "$SEL_LOG"
GW_BACKUP=""
CFG_BACKUP=""

echo "=== [4/4] Mode C: Zero-config multi-worker auto port offset (--workers 2 -> :19310 & :19311) + hot-reload + SIGTERM ==="
DEV_LOG="$(mktemp /tmp/kboot-dev-watch.XXXXXX)"
"$KBOOT_BIN" dev --dir "$ORDERS_DIR" --port 19310 --workers 2 > "$DEV_LOG" 2>&1 &
DEV_PID=$!

ok=0
for _ in $(seq 1 80); do
    if curl -fsS "http://127.0.0.1:19310/health" >/dev/null 2>&1 && curl -fsS "http://127.0.0.1:19311/health" >/dev/null 2>&1; then
        ok=1; break
    fi
    sleep 0.1
done
if [ "$ok" -ne 1 ]; then
    echo "ERROR: orders_api 2 workers (:19310 & :19311) did not become healthy"
    cat "$DEV_LOG"
    kill "$DEV_PID" 2>/dev/null || true
    exit 1
fi
echo "Zero-config 2-worker orders_api healthy on BOTH :19310 AND :19311!"

# Wait until kboot dev finishes printing kpm status and enters the watch loop before creating probe file
for _ in $(seq 1 40); do
    if grep -q "Watching " "$DEV_LOG" 2>/dev/null; then break; fi
    sleep 0.1
done
printf '// hot-reload trigger\n' > "$ORDERS_DIR/_watch_probe.k"
reloaded=0
for _ in $(seq 1 60); do
    if grep -q "Reloading" "$DEV_LOG" 2>/dev/null; then
        reloaded=1; break
    fi
    sleep 0.1
done
if [ "$reloaded" -ne 1 ]; then
    echo "ERROR: hot reload did not trigger!"
    cat "$DEV_LOG"
    kill "$DEV_PID" 2>/dev/null || true
    exit 1
fi

kill -TERM "$DEV_PID"
wait "$DEV_PID" || true
sleep 0.3
if curl -fsS "http://127.0.0.1:19310/health" >/dev/null 2>&1 || curl -fsS "http://127.0.0.1:19311/health" >/dev/null 2>&1; then
    echo "ERROR: worker still listening after kboot dev SIGTERM shutdown!"
    exit 1
fi
rm -f "$DEV_LOG"
echo "Mode C PASS! All built-in kpm dev server optimizations verified!"
