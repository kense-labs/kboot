#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export PATH="/opt/homebrew/bin:/opt/homebrew/opt/postgresql@16/bin:$PATH"

if ! command -v initdb >/dev/null 2>&1 || ! command -v pg_ctl >/dev/null 2>&1 || ! command -v psql >/dev/null 2>&1; then
  echo "ERROR: PostgreSQL CLI tools (initdb/pg_ctl/psql) not found on PATH" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PGDATA="$(mktemp -d /tmp/kboot_pg_rls.XXXXXX)"
PGPORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
BIN_OUT="/tmp/kboot_pg_rls_e2e_bin.$$"

cleanup() {
  pg_ctl -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$PGDATA" "$BIN_OUT"
}
trap cleanup EXIT

initdb -D "$PGDATA" -U postgres --locale=C --encoding=UTF8 --auth=scram-sha-256 --pwfile=<(printf 'kboot_pg_pw\n') >/dev/null
if ! pg_ctl -D "$PGDATA" -l "$PGDATA/pg.log" -o "-h 127.0.0.1 -p $PGPORT -k $PGDATA" start >/dev/null; then
  cat "$PGDATA/pg.log" >&2
  exit 1
fi

# Wait for readiness
for _ in $(seq 1 30); do
  if PGPASSWORD=kboot_pg_pw psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d postgres -c "SELECT 1;" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

# Create non-superuser app role (PostgreSQL superusers bypass RLS unless non-superuser role is used)
PGPASSWORD=kboot_pg_pw psql -h 127.0.0.1 -p "$PGPORT" -U postgres -d postgres -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE ROLE kboot_app LOGIN PASSWORD 'kboot_app_pw';
GRANT CREATE, USAGE ON SCHEMA public TO kboot_app;
CREATE TABLE kense_rls_docs (
    id SERIAL PRIMARY KEY,
    org_id TEXT NOT NULL,
    project_id TEXT NOT NULL,
    title TEXT NOT NULL
);
GRANT SELECT, INSERT, UPDATE, DELETE ON kense_rls_docs TO kboot_app;
GRANT USAGE, SELECT ON SEQUENCE kense_rls_docs_id_seq TO kboot_app;
ALTER TABLE kense_rls_docs ENABLE ROW LEVEL SECURITY;
ALTER TABLE kense_rls_docs FORCE ROW LEVEL SECURITY;
CREATE POLICY kense_tenant_isolation ON kense_rls_docs
    FOR ALL TO kboot_app
    USING (
        org_id = current_setting('app.org_id', true)
        AND project_id = current_setting('app.project_id', true)
    )
    WITH CHECK (
        org_id = current_setting('app.org_id', true)
        AND project_id = current_setting('app.project_id', true)
    );
SQL

cd "$SCRIPT_DIR"
k build pg_rls_pool_e2e.k --offline --locked -o "$BIN_OUT"
KBOOT_PG_RLS_URL="postgres://kboot_app:kboot_app_pw@127.0.0.1:${PGPORT}/postgres" "$BIN_OUT"
