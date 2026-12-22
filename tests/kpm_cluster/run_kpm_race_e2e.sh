#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
CLUSTER_DIR="$ROOT_DIR/tests/kpm_cluster"
K_BIN="${K:-k}"
KPM_BIN="${KPM_BIN:-$ROOT_DIR/build/kpm-prefix/bin/kpm}"

if [ ! -x "$KPM_BIN" ]; then
    echo "ERROR: kpm binary not found at $KPM_BIN"
    echo "Build it first with: KPM_K=$K_BIN /Volumes/GXF-Q-8T/kense/kpm/install.sh --prefix $ROOT_DIR/build/kpm-prefix"
    exit 1
fi

K_BUILD_FLAGS="${K_BUILD_FLAGS:--O2}"
echo "=== [1/4] Building KBoot v0.6.0 microservices (ledger-svc + gateway-svc) ==="
mkdir -p "$CLUSTER_DIR/build"
(
    cd "$CLUSTER_DIR"
    "$K_BIN" build ledger_svc.k $K_BUILD_FLAGS --offline --locked -o build/ledger-svc
    "$K_BIN" build gateway_svc.k $K_BUILD_FLAGS --offline --locked -o build/gateway-svc
)

KPM_ROOT="$(mktemp -d /tmp/kpm-kboot-race.XXXXXX)"
DB_PATH="$KPM_ROOT/kboot_race.db"
export KPM_ROOT KPM_BIN DATABASE_PATH="$DB_PATH"

cleanup() {
    "$KPM_BIN" shutdown >/dev/null 2>&1 || true
    rm -rf "$KPM_ROOT"
}
trap cleanup EXIT

echo "=== [2/4] Initializing shared SQLite WAL schema ==="
DATABASE_PATH="$DB_PATH" "$CLUSTER_DIR/build/ledger-svc" --init-only

echo "=== [3/4] Provisioning 5-process cluster under ./kpm (3 x ledger + 2 x gateway --depends ledger) ==="
printf 'server { port = 0 }\n' > "$KPM_ROOT/kpm.kcl"

"$KPM_BIN" add --name ledger --no-autostart --startsecs 0 --stopsecs 5 \
    --numprocs 3 --process-name 'ledger-{num}' \
    --env "DATABASE_PATH=$DB_PATH" \
    --env "BASE_PORT=19100" \
    -- "$CLUSTER_DIR/build/ledger-svc"

"$KPM_BIN" add --name gateway --no-autostart --startsecs 0 --stopsecs 5 \
    --numprocs 2 --process-name 'gateway-{num}' \
    --depends ledger \
    --env "DATABASE_PATH=$DB_PATH" \
    --env "BASE_PORT=19200" \
    -- "$CLUSTER_DIR/build/gateway-svc"

"$KPM_BIN" check
# Starting `gateway` verifies ./kpm automatically starts dependency `ledger` (3 procs) before `gateway` (2 procs)!
"$KPM_BIN" start gateway
"$KPM_BIN" list

RUNNING_COUNT="$("$KPM_BIN" list | grep -c 'RUNNING' || true)"
if [ "$RUNNING_COUNT" -ne 5 ]; then
    echo "ERROR: Expected 5 RUNNING processes in ./kpm, got $RUNNING_COUNT"
    "$KPM_BIN" list
    exit 1
fi

echo "=== [4/4] Running 6 multi-process concurrency race-condition stress scenarios ==="
python3 "$CLUSTER_DIR/race_e2e.py"

echo "=== Verifying clean ./kpm graceful shutdown ==="
"$KPM_BIN" shutdown
echo "=== ./kpm cluster shutdown verified cleanly! ==="
