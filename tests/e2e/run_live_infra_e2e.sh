#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export PATH="/opt/homebrew/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KENSE_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
REDIS_BIN="$(command -v redis-server || true)"
KMQ_BIN="${KMQ_BIN:-$KENSE_ROOT/kmq/build/kmq}"
KFS_BIN="${KFS_BIN:-$KENSE_ROOT/kfs/build/kfs}"

for bin in "$REDIS_BIN" "$KMQ_BIN" "$KFS_BIN"; do
  if [ -z "$bin" ] || [ ! -x "$bin" ]; then
    echo "ERROR: required live infrastructure binary missing or not executable: $bin" >&2
    exit 1
  fi
done

TMPDIR_ROOT="$(mktemp -d /tmp/kboot_live_infra.XXXXXX)"
BIN_OUT="/tmp/kboot_live_infra_e2e.$$"

pick_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

REDIS_PORT="$(pick_port)"
KMQ_HTTP_PORT="$(pick_port)"
KMQ_TCP_PORT="$(pick_port)"
KFS_PORT="$(pick_port)"

PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do
    kill -TERM "$p" >/dev/null 2>&1 || true
  done
  sleep 0.1
  for p in "${PIDS[@]:-}"; do
    kill -KILL "$p" >/dev/null 2>&1 || true
  done
  rm -rf "$TMPDIR_ROOT" "$BIN_OUT"
}
trap cleanup EXIT

wait_tcp() {
  local port="$1"
  local name="$2"
  for _ in $(seq 1 60); do
    if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); rc=s.connect_ex(('127.0.0.1',$port)); s.close(); sys.exit(0 if rc==0 else 1)"; then
      return 0
    fi
    sleep 0.1
  done
  echo "ERROR: $name did not listen on 127.0.0.1:$port" >&2
  exit 1
}

# 1. Start LIVE Redis
mkdir -p "$TMPDIR_ROOT/redis" "$TMPDIR_ROOT/kmq" "$TMPDIR_ROOT/kfs"
"$REDIS_BIN" --bind 127.0.0.1 --port "$REDIS_PORT" --save "" --appendonly no --dir "$TMPDIR_ROOT/redis" \
  >"$TMPDIR_ROOT/redis.log" 2>&1 &
PIDS+=($!); disown || true
wait_tcp "$REDIS_PORT" "redis-server"

# 2. Start LIVE KMQ
"$KMQ_BIN" server -d "$TMPDIR_ROOT/kmq" --host 127.0.0.1 \
  --http-port "$KMQ_HTTP_PORT" --tcp-port "$KMQ_TCP_PORT" --ws-port 0 \
  --with-default-root-credentials >"$TMPDIR_ROOT/kmq.log" 2>&1 &
PIDS+=($!); disown || true
wait_tcp "$KMQ_HTTP_PORT" "kmq"

# Bootstrap KMQ JWT token, stream `kense`, and topic `meter`
KMQ_TOKEN="$(curl -sf -X POST "http://127.0.0.1:${KMQ_HTTP_PORT}/users/login" \
  -H "Content-Type: application/json" \
  -d '{"username":"iggy","password":"iggy"}' \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"]["token"])')"
curl -sf -X POST "http://127.0.0.1:${KMQ_HTTP_PORT}/streams" \
  -H "Authorization: Bearer ${KMQ_TOKEN}" -H "Content-Type: application/json" \
  -d '{"name":"kense"}' >/dev/null
curl -sf -X POST "http://127.0.0.1:${KMQ_HTTP_PORT}/streams/kense/topics" \
  -H "Authorization: Bearer ${KMQ_TOKEN}" -H "Content-Type: application/json" \
  -d '{"name":"meter","partitions_count":1,"compression_algorithm":"none","replication_factor":1}' >/dev/null

# 3. Start LIVE KFS and create SigV4 bucket `kboot-artifacts`
"$KFS_BIN" server -d "$TMPDIR_ROOT/kfs" --host 127.0.0.1 -p "$KFS_PORT" \
  --access-key kfsadmin --secret-key kfsadmin123 >"$TMPDIR_ROOT/kfs.log" 2>&1 &
PIDS+=($!); disown || true
wait_tcp "$KFS_PORT" "kfs"

AMZ_DATE="$(python3 - <<PY
import datetime, hashlib, hmac, http.client
now = datetime.datetime.now(datetime.timezone.utc)
amz_date = now.strftime("%Y%m%dT%H%M%SZ")
date_stamp = now.strftime("%Y%m%d")
host = "127.0.0.1:${KFS_PORT}"
ak, sk, reg = "kfsadmin", "kfsadmin123", "us-east-1"
ph = hashlib.sha256(b"").hexdigest()
canon = f"PUT\n/kboot-artifacts\n\nhost:{host}\nx-amz-content-sha256:{ph}\nx-amz-date:{amz_date}\n\nhost;x-amz-content-sha256;x-amz-date\n{ph}"
scope = f"{date_stamp}/{reg}/s3/aws4_request"
sts = f"AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{hashlib.sha256(canon.encode()).hexdigest()}"
def sign(k, m): return hmac.new(k, m.encode(), hashlib.sha256).digest()
k_sign = sign(sign(sign(sign(("AWS4"+sk).encode(), date_stamp), reg), "s3"), "aws4_request")
sig = hmac.new(k_sign, sts.encode(), hashlib.sha256).hexdigest()
c = http.client.HTTPConnection("127.0.0.1", ${KFS_PORT}, timeout=5)
c.request("PUT", "/kboot-artifacts", headers={
    "Host": host, "x-amz-content-sha256": ph, "x-amz-date": amz_date,
    "Authorization": f"AWS4-HMAC-SHA256 Credential={ak}/{scope}, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature={sig}"
})
r = c.getresponse(); r.read(); c.close()
assert r.status in (200, 201), f"bucket create failed: {r.status}"
print(amz_date)
PY
)"

cd "$SCRIPT_DIR"
k build live_infra_e2e.k --offline --locked -o "$BIN_OUT"
KBOOT_LIVE_REDIS_PORT="$REDIS_PORT" \
KBOOT_LIVE_KMQ_PORT="$KMQ_HTTP_PORT" \
KBOOT_LIVE_KMQ_TOKEN="$KMQ_TOKEN" \
KBOOT_LIVE_KFS_PORT="$KFS_PORT" \
KBOOT_LIVE_AMZ_DATE="$AMZ_DATE" \
"$BIN_OUT"
