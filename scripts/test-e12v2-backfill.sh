#!/usr/bin/env bash
# E12v.2: backfill canônico sobre dados legados (pré-migration).
# Aplica as migrations anteriores a 20261224, semeia telefones no formato antigo
# (celular sem o 9), aplica as migrations da fatia e confere a forma canônica.
# Depois repete com colisão (mesmo telefone com e sem o 9) e exige falha alta.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PG_BIN="${PG_BIN:-/usr/lib/postgresql/16/bin}"
PORT="${PG_PORT:-5497}"
DATA="$(mktemp -d)"
if [ "$(id -u)" = "0" ]; then chown postgres "$DATA"; fi
run() { if [ "$(id -u)" = "0" ]; then su postgres -c "$*"; else bash -c "$*"; fi; }

run "$PG_BIN/initdb -D $DATA/db -A trust -U postgres >/dev/null"
run "$PG_BIN/pg_ctl -D $DATA/db -o '-p $PORT -k /tmp' -l $DATA/log start >/dev/null"
trap 'run "$PG_BIN/pg_ctl -D $DATA/db stop" >/dev/null; rm -rf "$DATA"' EXIT
sleep 2
psql -h /tmp -p "$PORT" -U postgres -v ON_ERROR_STOP=1 -qAt \
  -c "create role anon; create role authenticated; create role service_role;" >/dev/null

apply_upto() { # $1 banco, $2 prefixo máximo exclusivo
  local db="$1" upto="$2" f base
  # papéis são do cluster inteiro: no segundo banco, stubs sem os create role
  grep -v '^create role' "$ROOT/supabase/tests/local-stubs.sql" > "$DATA/stubs.sql"
  psql -h /tmp -p "$PORT" -U postgres -d "$db" -v ON_ERROR_STOP=1 -qAt \
    -f "$DATA/stubs.sql" >/dev/null
  for f in $(ls "$ROOT/supabase/migrations"/*.sql | sort); do
    base="$(basename "$f")"
    if [[ "$base" < "$upto" ]]; then
      psql -h /tmp -p "$PORT" -U postgres -d "$db" -v ON_ERROR_STOP=1 -qAt -1 -f "$f" >/dev/null
    fi
  done
}
apply_from() { # $1 banco, $2 prefixo mínimo inclusivo
  local db="$1" from="$2" f base
  for f in $(ls "$ROOT/supabase/migrations"/*.sql | sort); do
    base="$(basename "$f")"
    if [[ ! "$base" < "$from" ]]; then
      psql -h /tmp -p "$PORT" -U postgres -d "$db" -v ON_ERROR_STOP=1 -qAt -1 -f "$f" >/dev/null
    fi
  done
}
q() { psql -h /tmp -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt -c "$2"; }

# ---------------------------------------------------------- caminho feliz
q postgres "create database backfill_ok" >/dev/null
apply_upto backfill_ok 20261224
q backfill_ok "insert into auth.users values ('00000000-0000-0000-0000-00000000e301', '{\"business_name\":\"Backfill\",\"owner_whatsapp\":\"+552188880999\"}')" >/dev/null
q backfill_ok "insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Antigo', '+552188880001', now(), 'manual' from businesses where name = 'Backfill'" >/dev/null
q backfill_ok "insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Fixo', '+552134560001', now(), 'manual' from businesses where name = 'Backfill'" >/dev/null
q backfill_ok "insert into opt_outs (business_id, phone_e164, source)
  select id, '+552177770002', 'whatsapp_reply' from businesses where name = 'Backfill'" >/dev/null
q backfill_ok "insert into whatsapp_connections (business_id, provider, instance_id, phone_e164, status)
  select id, 'zapi', 'LEGADO1', '+552166660003', 'disconnected' from businesses where name = 'Backfill'" >/dev/null
apply_from backfill_ok 20261224
# idempotência: reaplicar o backfill (updates da migration) não muda nada
GOT="$(q backfill_ok "select string_agg(phone_e164, ',' order by name) from customers")"
[ "$GOT" = "+5521988880001,+552134560001" ] || { echo "FALHA customers: $GOT"; exit 1; }
GOT="$(q backfill_ok "select phone_e164 from opt_outs")"
[ "$GOT" = "+5521977770002" ] || { echo "FALHA opt_outs: $GOT"; exit 1; }
GOT="$(q backfill_ok "select owner_whatsapp_e164 from businesses where name = 'Backfill'")"
[ "$GOT" = "+5521988880999" ] || { echo "FALHA owner_whatsapp: $GOT"; exit 1; }
GOT="$(q backfill_ok "select phone_e164 from whatsapp_connections")"
[ "$GOT" = "+5521966660003" ] || { echo "FALHA connection phone: $GOT"; exit 1; }
echo "OK: backfill canoniza customers/opt_outs/owner/conexão; fixo intocado"

# ---------------------------------------------------------- colisão falha alto
q postgres "create database backfill_collision" >/dev/null
apply_upto backfill_collision 20261224
q backfill_collision "insert into auth.users values ('00000000-0000-0000-0000-00000000e302', '{\"business_name\":\"Colisao\"}')" >/dev/null
q backfill_collision "insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Sem9', '+552188880001', now(), 'manual' from businesses where name = 'Colisao'" >/dev/null
q backfill_collision "insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Com9', '+5521988880001', now(), 'manual' from businesses where name = 'Colisao'" >/dev/null
if apply_from backfill_collision 20261224 2>"$DATA/collision.err"; then
  echo "FALHA: colisão canônica não abortou a migration"
  exit 1
fi
grep -q "colisão canônica" "$DATA/collision.err" || { echo "FALHA: erro inesperado"; cat "$DATA/collision.err"; exit 1; }
echo "OK: colisão canônica aborta a migration (resolução manual, sem fundir cliente)"
