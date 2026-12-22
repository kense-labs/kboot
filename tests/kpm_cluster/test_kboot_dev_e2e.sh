#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
KBOOT_BIN="${KBOOT_BIN:-$ROOT_DIR/build/kboot}"
CLUSTER_DIR="$ROOT_DIR/tests/kpm_cluster"
ORDERS_DIR="$ROOT_DIR/examples/orders_api"
SEL_PID=""
DEV_PID=""
FOLLOW_PID=""
SEL_LOG=""
DEV_LOG=""
FOLLOW_LOG=""
CLI_TMP=""
GW_BACKUP=""
CFG_BACKUP=""
MODEA_LOG=""

if [ ! -x "$KBOOT_BIN" ]; then
    echo "ERROR: $KBOOT_BIN not built. Run 'make build-cli' first."
    exit 1
fi

for existing in "$CLUSTER_DIR/.kboot" "$ORDERS_DIR/.kboot" "$ORDERS_DIR/orders.db"* "$ORDERS_DIR/_watch_probe.k"; do
    if [[ -e "$existing" || -L "$existing" ]]; then
        echo "Existing development data at $existing. Run in a clean checkout." >&2
        exit 1
    fi
done

cleanup() {
    for p in "${FOLLOW_PID:-}" "${SEL_PID:-}" "${DEV_PID:-}"; do
        if [ -n "$p" ]; then
            kill "$p" 2>/dev/null || true
            for _ in $(seq 1 50); do
                kill -0 "$p" 2>/dev/null || break
                sleep 0.1
            done
            if kill -0 "$p" 2>/dev/null; then
                kill -KILL "$p" 2>/dev/null || true
            fi
            wait "$p" 2>/dev/null || true
        fi
    done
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
    if [[ -n "${CLI_TMP:-}" ]]; then rm -rf "$CLI_TMP"; fi
    rm -f "${MODEA_LOG:-}" "${SEL_LOG:-}" "${DEV_LOG:-}" "${FOLLOW_LOG:-}"
    rm -rf "$CLUSTER_DIR/.kboot" "$ORDERS_DIR/.kboot" "$ORDERS_DIR/orders.db"* "$ORDERS_DIR/_watch_probe.k"
}
trap cleanup EXIT
MODEA_LOG="$(mktemp /tmp/kboot-dev-modea.XXXXXX)"

echo "=== [1/4] kboot doctor ==="
"$KBOOT_BIN" doctor

echo "=== [1b/4] Full CLI subcommands, scaffolding generators & validation E2E ==="
CLI_TMP="$(mktemp -d /tmp/kboot-cli-e2e.XXXXXX)"
"$KBOOT_BIN" >/dev/null
"$KBOOT_BIN" --help >/dev/null
"$KBOOT_BIN" --version | grep -q "kboot 1.0.0"
(
    cd "$CLI_TMP"
    "$KBOOT_BIN" new demo_app >/dev/null
    test -f demo_app/main.k
    "$KBOOT_BIN" make:aggregate billing Invoice >/dev/null
    "$KBOOT_BIN" make:model Invoice invoices >/dev/null
    "$KBOOT_BIN" make:listener invoice.paid send_invoice_receipt >/dev/null
    "$KBOOT_BIN" make:controller orders >/dev/null
    "$KBOOT_BIN" make:migration 001_init create_orders >/dev/null
    "$KBOOT_BIN" make:job billing charge_card >/dev/null
    "$KBOOT_BIN" make:workflow checkout.saga >/dev/null
)
expect_rejection() {
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    if (( rc == 0 || rc >= 126 )); then
        echo "expected a clean rejection, got exit $rc for $*" >&2
        return 1
    fi
}
# Negative validation checks (must exit non-zero cleanly)
expect_rejection "$KBOOT_BIN" unknown_cmd_xyz
expect_rejection "$KBOOT_BIN" dev --host "bad host"
expect_rejection "$KBOOT_BIN" dev --port 0
expect_rejection "$KBOOT_BIN" dev --workers 999
expect_rejection "$KBOOT_BIN" dev --proxy 99999
expect_rejection "$KBOOT_BIN" dev --unknown-flag
expect_rejection "$KBOOT_BIN" dev --dir "$CLI_TMP/does_not_exist_999" --once
expect_rejection "$KBOOT_BIN" dev --dir "$ORDERS_DIR" --host 127.0.0.1 --port 65535 --workers 2 --once
expect_rejection "$KBOOT_BIN" dev:install-kpm --prefix
expect_rejection "$KBOOT_BIN" dev:install-kpm --bad-flag
expect_rejection env HOME="" "$KBOOT_BIN" dev:install-kpm
expect_rejection "$KBOOT_BIN" dev:status --bad-flag
# Empty project dir & broken K source compile error path (also exercises --entry flag!)
mkdir -p "$CLI_TMP/empty_proj" "$CLI_TMP/broken_proj"
expect_rejection "$KBOOT_BIN" dev --dir "$CLI_TMP/empty_proj" --once
printf 'fn main() { invalid syntax ??? }\n' > "$CLI_TMP/broken_proj/bad.k"
expect_rejection "$KBOOT_BIN" dev --dir "$CLI_TMP/broken_proj" --entry bad.k --once
# Unknown depends in kboot.dev.kcl rejected before kpm shutdown
mkdir -p "$CLI_TMP/bad_dep"
cat > "$CLI_TMP/bad_dep/kboot.dev.kcl" <<'EOF'
service "api" {
    cmd = "sleep 5"
    depends = "missing_dep"
}
EOF
expect_rejection "$KBOOT_BIN" dev --dir "$CLI_TMP/bad_dep" --config "$CLI_TMP/bad_dep/kboot.dev.kcl" --no-watch --once
# cmd + health_cmd + health_every + pre_start + abs cwd service topology smoke
mkdir -p "$CLI_TMP/cmd_svc"
cat > "$CLI_TMP/cmd_svc/kboot.dev.kcl" <<EOF
service "worker" {
    cmd = "sleep 30"
    cwd = "$CLI_TMP/cmd_svc"
    pre_start = "true"
    health_cmd = "true"
    health_every = 5
}
EOF
"$KBOOT_BIN" dev --dir "$CLI_TMP/cmd_svc" --config "$CLI_TMP/cmd_svc/kboot.dev.kcl" --host 127.0.0.1 --no-watch --once >/dev/null
"$KBOOT_BIN" dev:stop --dir "$CLI_TMP/cmd_svc" >/dev/null 2>&1 || true
# Exercise both installer destinations using the real sibling KPM package.
KPM_SOURCE="${KPM_SOURCE:-$ROOT_DIR/../kpm}"
test -s "$KPM_SOURCE/k.lock"
mkdir -p "$CLI_TMP/proj" "$CLI_TMP/inst_prefix" "$CLI_TMP/home"
ln -s "$KPM_SOURCE" "$CLI_TMP/kpm"
cp "$KBOOT_BIN" "$CLI_TMP/proj/kboot_probe"
(
    cd "$CLI_TMP/proj"
    export K_HOME="${K_HOME:-$HOME/.klang}"
    ./kboot_probe dev:install-kpm --prefix "$CLI_TMP/inst_prefix"
    "$CLI_TMP/inst_prefix/bin/kpm" --version
    HOME="$CLI_TMP/home" ./kboot_probe dev:install-kpm
    "$CLI_TMP/home/.local/bin/kpm" --version
    # Check both absent PATH and the real $HOME/.local/bin fallback.
    rc=0
    env -i PATH="/nonexistent" HOME="$CLI_TMP/empty-home" ./kboot_probe doctor > "$CLI_TMP/missing.log" 2>&1 || rc=$?
    test "$rc" -lt 126
    grep -q 'not found' "$CLI_TMP/missing.log"
    ln -s "$(command -v k)" "$CLI_TMP/home/.local/bin/k"
    env -i PATH="/nonexistent" HOME="$CLI_TMP/home" ./kboot_probe doctor > "$CLI_TMP/doctor.log" 2>&1
    grep -q 'kpm dev supervisor' "$CLI_TMP/doctor.log"
)
rm -rf "$CLI_TMP"
echo "CLI subcommands & validation E2E PASS!"

echo "=== [2/4] Mode A: Multi-service kboot dev (parallel build + TCP [READY] banner + dev:status) ==="
"$KBOOT_BIN" dev --dir "$CLUSTER_DIR" --once | tee "$MODEA_LOG"
grep -q '\[READY\]' "$MODEA_LOG"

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
rm -f "$MODEA_LOG"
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

# Exercise --proxy Expect: 100-continue, Transfer-Encoding: chunked, Content-Length POST, and malformed chunked/Host rejection
curl -fsS -H "Expect: 100-continue" -H "Content-Type: application/json" -X POST \
    -d '{"id":"proxy_acc1","balance_cents":500}' "http://127.0.0.1:19290/v1/accounts/seed" >/dev/null
curl -fsS -H "Transfer-Encoding: chunked" -H "Content-Type: application/json" -X POST \
    -d '{"id":"proxy_acc2","balance_cents":600}' "http://127.0.0.1:19290/v1/accounts/seed" >/dev/null
python3 - <<'PYEOF'
import socket
for raw in [
    b"POST /v1/accounts/seed HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\n",
    b"GET /v1/stats HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
    b"BADLINE\r\n\r\n",
]:
    s = socket.create_connection(("127.0.0.1", 19290), timeout=2)
    s.sendall(raw)
    resp = s.recv(512)
    s.close()
    assert b"400" in resp, f"expected 400 from proxy, got {resp!r}"
PYEOF
echo "Built-in --proxy 100-continue, chunked & malformed request hardening PASS!"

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
FOLLOW_PID=""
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
SEL_PID=""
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

# Pass-5 E2E: exercise orders_api @RequireAuth / @RequireRole / @Email / @Range / pagination across both workers + invalid make:* exit code
set +e
"$KBOOT_BIN" make:model "BadName" 'bad";pwn()' >/dev/null 2>&1
BAD_MAKE_RC=$?
set -e
if [ "$BAD_MAKE_RC" -ne 2 ]; then
    echo "ERROR: invalid make:model should exit 2, got $BAD_MAKE_RC"
    kill "$DEV_PID" 2>/dev/null || true
    exit 1
fi
python3 - <<'PY'
import base64, hashlib, hmac, json, time, urllib.error, urllib.request

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def sign_jwt(claims: dict, secret: str) -> str:
    h = b64u(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
    p = b64u(json.dumps(claims, separators=(",", ":")).encode())
    sig = b64u(hmac.new(secret.encode(), f"{h}.{p}".encode(), hashlib.sha256).digest())
    return f"{h}.{p}.{sig}"

def req(port: int, method: str, path: str, body=None, token=None):
    data = json.dumps(body).encode() if body is not None else None
    hdrs = {}
    if data is not None:
        hdrs["Content-Type"] = "application/json"
    if token:
        hdrs["Authorization"] = f"Bearer {token}"
    r = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, resp.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

sec = "dev-orders-secret"
now = int(time.time())
viewer_tok = sign_jwt({"sub": "u1", "role": "viewer", "exp": now + 300}, sec)
op_tok = sign_jwt({"sub": "u2", "role": "operator", "exp": now + 300}, sec)

st, _ = req(19310, "GET", "/v1/orders")
assert st == 401, f"expected 401 unauth, got {st}"
st, _ = req(19310, "POST", "/v1/orders", {"customerEmail": "a@b.com", "amountCents": 100}, viewer_tok)
assert st == 403, f"expected 403 viewer role, got {st}"
st, _ = req(19310, "POST", "/v1/orders", {"customerEmail": "not-an-email", "amountCents": 100}, op_tok)
assert st == 422, f"expected 422 bad email, got {st}"
st, raw = req(19310, "POST", "/v1/orders", {"customerEmail": "  alice@example.com  ", "amountCents": 2500}, op_tok)
assert st == 201, f"expected 201 create order, got {st} {raw}"
created = json.loads(raw)
assert created["customerEmail"] == "alice@example.com" and created["amountCents"] == 2500, created
oid = created["id"]
st, raw2 = req(19311, "GET", f"/v1/orders/{oid}", token=viewer_tok)
assert st == 200 and oid in raw2, f"cross-worker GET failed: {st} {raw2}"
st, raw3 = req(19311, "GET", "/v1/orders?page=1&per_page=5", token=viewer_tok)
page_obj = json.loads(raw3)
assert st == 200 and page_obj["meta"]["per_page"] == 5 and len(page_obj["data"]) >= 1, page_obj
print("Mode C orders_api live auth/role/validation/CRUD/pagination E2E PASS!")
PY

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
DEV_PID=""
sleep 0.3
if curl -fsS "http://127.0.0.1:19310/health" >/dev/null 2>&1 || curl -fsS "http://127.0.0.1:19311/health" >/dev/null 2>&1; then
    echo "ERROR: worker still listening after kboot dev SIGTERM shutdown!"
    exit 1
fi
rm -f "$DEV_LOG"
echo "Mode C PASS! All built-in kpm dev server optimizations verified!"
