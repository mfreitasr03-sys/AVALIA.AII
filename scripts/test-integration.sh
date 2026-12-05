#!/usr/bin/env bash
# Teste de ponta a ponta sem Docker: Postgres 16 local + migrações + Z-API simulada.
# Requer Postgres 16 (initdb/pg_ctl no PATH ou em /usr/lib/postgresql/16/bin).
# Uso: scripts/test-integration.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PG_BIN="${PG_BIN:-/usr/lib/postgresql/16/bin}"
PORT="${PG_PORT:-5499}"
DATA="$(mktemp -d)"
RUN_AS=""
if [ "$(id -u)" = "0" ]; then chown postgres "$DATA"; RUN_AS="su postgres -c"; fi
run() { if [ -n "$RUN_AS" ]; then su postgres -c "$*"; else bash -c "$*"; fi; }

run "$PG_BIN/initdb -D $DATA/db -A trust -U postgres >/dev/null"
run "$PG_BIN/pg_ctl -D $DATA/db -o '-p $PORT -k /tmp' -l $DATA/log start >/dev/null"
trap 'run "$PG_BIN/pg_ctl -D $DATA/db stop" >/dev/null; rm -rf "$DATA"' EXIT
sleep 2

PSQL="psql -h /tmp -p $PORT -U postgres -v ON_ERROR_STOP=1 -q"
$PSQL -f "$ROOT/supabase/tests/local-stubs.sql"
for f in $(ls "$ROOT"/supabase/migrations/*.sql | sort); do $PSQL -1 -f "$f"; done

DATABASE_URL="postgresql://postgres@/postgres?host=/tmp&port=$PORT" \
  pnpm --filter web exec vitest run --config vitest.integration.mts
