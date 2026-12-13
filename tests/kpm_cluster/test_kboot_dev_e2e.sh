#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
KBOOT_BIN="$ROOT_DIR/build/kboot"
CLUSTER_DIR="$ROOT_DIR/tests/kpm_cluster"
ORDERS_DIR="$ROOT_DIR/examples/orders_api"

if [ ! -x "$KBOOT_BIN" ]; then
    echo "ERROR: $KBOOT_BIN not built. Run 'make build-cli' first."
    exit 1
fi

cleanup() {
    "$KBOOT_BIN" dev:stop --dir "$CLUSTER_DIR" >/dev/null 2>&1 || true
    "$KBOOT_BIN" dev:stop --dir "$ORDERS_DIR" >/dev/null 2>&1 || true
    rm -rf "$CLUSTER_DIR/.kboot" "$ORDERS_DIR/.kboot" "$ORDERS_DIR/orders.db"* "$ORDERS_DIR/_watch_probe.k"
}
trap cleanup EXIT

echo "=== [1/3] kboot doctor (checks k compiler & kpm supervisor) ==="
"$KBOOT_BIN" doctor

echo "=== [2/3] Mode A: Multi-service kboot dev (kboot.dev.kcl -> 5 OS processes via kpm) ==="
"$KBOOT_BIN" dev --dir "$CLUSTER_DIR" --once

PS_OUT="$("$KBOOT_BIN" dev:ps --dir "$CLUSTER_DIR")"
echo "$PS_OUT"
RUNNING="$(printf '%s\n' "$PS_OUT" | grep -c 'RUNNING' || true)"
if [ "$RUNNING" -ne 5 ]; then
    echo "ERROR: Expected 5 RUNNING workers from kboot dev, got $RUNNING"
    exit 1
fi

# Verify all 5 ports respond /health and cross-service RPC works
for p in 19100 19101 19102 19200 19201; do
    ok=0
    for _ in $(seq 1 40); do
        if curl -fsS "http://127.0.0.1:$p/health" >/dev/null 2>&1; then
            ok=1; break
        fi
        sleep 0.1
    done
    if [ "$ok" -ne 1 ]; then
        echo "ERROR: port $p never became healthy"
        exit 1
    fi
done

curl -fsS -X POST "http://127.0.0.1:19100/v1/accounts/seed" \
    -H "Content-Type: application/json" -d '{"id":"dev_acc","balance_cents":5000}' >/dev/null
RESP="$(curl -fsS -X POST "http://127.0.0.1:19200/v1/proxy/debit/dev_acc" \
    -H "Content-Type: application/json" -d '{"amount_cents":300}')"
echo "Cross-service RPC via kboot dev gateway->ledger: $RESP"
echo "$RESP" | grep -q '"balance_cents":4700'

echo "--- Testing kboot dev:logs & kboot dev:restart ---"
"$KBOOT_BIN" dev:logs --dir "$CLUSTER_DIR" ledger | head -n 5
"$KBOOT_BIN" dev:restart --dir "$CLUSTER_DIR" gateway
"$KBOOT_BIN" dev:stop --dir "$CLUSTER_DIR"
echo "Mode A PASS!"

echo "=== [3/3] Mode B: Zero-config kboot dev with live hot-reload watcher + SIGTERM shutdown ==="
DEV_LOG="$(mktemp /tmp/kboot-dev-watch.XXXXXX)"
"$KBOOT_BIN" dev --dir "$ORDERS_DIR" --port 19310 --workers 1 > "$DEV_LOG" 2>&1 &
DEV_PID=$!

ok=0
for _ in $(seq 1 80); do
    if curl -fsS "http://127.0.0.1:19310/health" >/dev/null 2>&1; then
        ok=1; break
    fi
    sleep 0.1
done
if [ "$ok" -ne 1 ]; then
    echo "ERROR: orders_api under kboot dev did not become healthy"
    cat "$DEV_LOG"
    kill "$DEV_PID" 2>/dev/null || true
    exit 1
fi
echo "orders_api healthy on :19310"

# Trigger file watcher hot-reload by creating a watched .k file inside project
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

# Verify endpoint is still healthy after hot-reload restart
ok2=0
for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:19310/health" >/dev/null 2>&1; then
        ok2=1; break
    fi
    sleep 0.1
done
if [ "$ok2" -ne 1 ]; then
    echo "ERROR: orders_api unhealthy after hot-reload"
    cat "$DEV_LOG"
    kill "$DEV_PID" 2>/dev/null || true
    exit 1
fi
echo "Hot-reload verified cleanly!"

# Send SIGTERM and verify graceful kpm shutdown + zero lingering listener
kill -TERM "$DEV_PID"
wait "$DEV_PID" || true
sleep 0.3
if curl -fsS "http://127.0.0.1:19310/health" >/dev/null 2>&1; then
    echo "ERROR: worker still listening after kboot dev SIGTERM shutdown!"
    exit 1
fi
rm -f "$DEV_LOG"
echo "Mode B PASS! Built-in kpm dev server E2E fully verified!"
