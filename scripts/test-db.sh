#!/usr/bin/env bash
# Testes de banco sem Docker: permissões (grants) e corrida na reserva da fila.
# Postgres 16 local + supabase/tests/local-stubs.sql + migrações.
# Uso: scripts/test-db.sh            (todas as migrações)
#      MIGRATIONS_DIR=/outra/pasta scripts/test-db.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MIGRATIONS_DIR="${MIGRATIONS_DIR:-$ROOT/supabase/migrations}"
PG_BIN="${PG_BIN:-/usr/lib/postgresql/16/bin}"
PORT="${PG_PORT:-5498}"
DATA="$(mktemp -d)"
if [ "$(id -u)" = "0" ]; then chown postgres "$DATA"; fi
run() { if [ "$(id -u)" = "0" ]; then su postgres -c "$*"; else bash -c "$*"; fi; }

run "$PG_BIN/initdb -D $DATA/db -A trust -U postgres >/dev/null"
run "$PG_BIN/pg_ctl -D $DATA/db -o '-p $PORT -k /tmp' -l $DATA/log start >/dev/null"
trap 'run "$PG_BIN/pg_ctl -D $DATA/db stop" >/dev/null; rm -rf "$DATA"' EXIT
sleep 2

PSQL="psql -h /tmp -p $PORT -U postgres -v ON_ERROR_STOP=1 -qAt"
$PSQL -f "$ROOT/supabase/tests/local-stubs.sql"
for f in $(ls "$MIGRATIONS_DIR"/*.sql | sort); do $PSQL -1 -f "$f"; done

# ---------------------------------------------------------------------------
# Permissões (só se o arquivo existir)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/permissions.sql" ] && [ "${SKIP_PERMISSIONS:-0}" != "1" ]; then
  echo "== permissões"
  $PSQL -f "$ROOT/supabase/tests/permissions.sql"
fi

# ---------------------------------------------------------------------------
# Créditos e pagamentos: integridade, RLS e grants
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/credits.sql" ]; then
  echo "== créditos e pagamentos"
  $PSQL -f "$ROOT/supabase/tests/credits.sql"
fi

# ---------------------------------------------------------------------------
# Corrida: claim_due_messages x claim_message ("Disparar agora") na mesma mensagem
# ---------------------------------------------------------------------------
echo "== corrida na reserva"
$PSQL <<'SQL' >/dev/null
insert into auth.users values ('00000000-0000-0000-0000-0000000000c1', '{"business_name":"Corrida"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente', '+5521911112222', now(), 'manual' from businesses where name = 'Corrida';
insert into appointments (business_id, customer_id, served_at)
  select c.business_id, c.id, now() - interval '3 hours' from customers c join businesses b on b.id = c.business_id where b.name = 'Corrida';
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
  select a.business_id, a.id, a.customer_id, now() - interval '1 minute', 'RACE0001'
  from appointments a join businesses b on b.id = a.business_id where b.name = 'Corrida';

-- Cópia do corpo REAL da função, só com uma pausa de 2 s depois de a consulta tirar o snapshot.
do $$
declare src text;
begin
  select prosrc into src from pg_proc where proname = 'claim_due_messages';
  src := regexp_replace(src, 'from messages\s+where status in', 'from messages, (select pg_sleep(2)) as test_delay where status in');
  if position('test_delay' in src) = 0 then raise exception 'falha ao injetar a pausa'; end if;
  execute format('create function claim_due_messages_slow(p_limit int default 50) returns setof messages
                  language plpgsql security definer set search_path = public as %L', src);
end $$;
SQL

MSG_ID=$($PSQL -c "select id from messages where token = 'RACE0001'")
BIZ_ID=$($PSQL -c "select business_id from messages where token = 'RACE0001'")

# B (cron) começa e fica parado depois do snapshot; A ("Disparar agora") reserva e confirma nesse meio-tempo.
$PSQL -c "select count(*) from claim_due_messages_slow(50) where id = '$MSG_ID'" > "$DATA/cron.out" &
CRON_PID=$!
sleep 0.7
MANUAL=$($PSQL -c "select count(*) from claim_message('$MSG_ID', '$BIZ_ID')")
wait $CRON_PID
CRON=$(cat "$DATA/cron.out")

echo "Disparar agora reservou: $MANUAL | cron reservou a mesma mensagem: $CRON"
if [ "$MANUAL" = "1" ] && [ "$CRON" = "0" ]; then
  echo "OK: só uma reserva"
else
  echo "FALHA: a mesma mensagem foi reservada duas vezes"
  exit 1
fi
