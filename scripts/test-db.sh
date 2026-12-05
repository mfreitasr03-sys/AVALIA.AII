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
# Regras financeiras (C2): apply_payment_event, tolerância, permissões
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/payments.sql" ]; then
  echo "== pagamentos"
  $PSQL -f "$ROOT/supabase/tests/payments.sql"
fi

# ---------------------------------------------------------------------------
# Fila de eventos financeiros (C3a)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/billing_events.sql" ]; then
  echo "== fila de eventos financeiros"
  $PSQL -f "$ROOT/supabase/tests/billing_events.sql"
fi

# ---------------------------------------------------------------------------
# Início da assinatura e elegibilidade por tipo de crédito (C4a)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/subscribe.sql" ]; then
  echo "== início da assinatura e elegibilidade de créditos"
  $PSQL -f "$ROOT/supabase/tests/subscribe.sql"
fi

# ---------------------------------------------------------------------------
# Troca de plano agendada (C4b-1)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/plan_changes.sql" ]; then
  echo "== troca de plano"
  $PSQL -f "$ROOT/supabase/tests/plan_changes.sql"
fi

# ---------------------------------------------------------------------------
# Envio incerto: send_uncertain só sai com confirmação
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/uncertain.sql" ]; then
  echo "== envio incerto"
  $PSQL -f "$ROOT/supabase/tests/uncertain.sql"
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

# ---------------------------------------------------------------------------
# Corrida no crédito: reservas simultâneas (mesma mensagem; mensagens diferentes pelo último crédito)
# ---------------------------------------------------------------------------
echo "== corrida no crédito"
$PSQL <<'SQL' >/dev/null
insert into auth.users values ('00000000-0000-0000-0000-0000000000c2', '{"business_name":"Corrida Credito"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente', '+5521911113333', now(), 'manual' from businesses where name = 'Corrida Credito';
insert into appointments (business_id, customer_id, served_at)
  select c.business_id, c.id, now() from customers c join businesses b on b.id = c.business_id, generate_series(1, 4)
   where b.name = 'Corrida Credito';
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
  select a.business_id, a.id, a.customer_id, now(), 'CRDRACE' || row_number() over ()
    from appointments a join businesses b on b.id = a.business_id where b.name = 'Corrida Credito';
-- deixa 2 créditos no trial (10 - 8)
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select g.business_id, g.id, 'consume', -8, (select id from messages where token = 'CRDRACE1')
    from credit_grants g join businesses b on b.id = g.business_id where b.name = 'Corrida Credito';
SQL
mid() { $PSQL -c "select id from messages where token = 'CRDRACE$1'"; }
left_credits() { $PSQL -c "select remaining from credit_grants g join businesses b on b.id = g.business_id where b.name = 'Corrida Credito'"; }
race() { # $1 e $2: mensagens; a sessão 1 segura a transação por 2 s
  $PSQL -c "begin; select reserve_credit('$1'); select pg_sleep(2); commit;" > "$DATA/r1.out" &
  local pid=$!
  sleep 0.7
  R2=$($PSQL -c "select reserve_credit('$2')")
  wait $pid
  R1=$(head -1 "$DATA/r1.out")
}

M2=$(mid 2); race "$M2" "$M2"; LEFT=$(left_credits)
echo "mesma mensagem: $R1 / $R2 | saldo: $LEFT"
if [ "$R1" != "reserved" ] || [ "$R2" != "already_reserved" ] || [ "$LEFT" != "1" ]; then echo "FALHA: reserva duplicada da mesma mensagem"; exit 1; fi

race "$(mid 3)" "$(mid 4)"; LEFT=$(left_credits)
echo "último crédito: $R1 / $R2 | saldo: $LEFT"
if [ "$R1" != "reserved" ] || [ "$R2" != "no_credit" ] || [ "$LEFT" != "0" ]; then echo "FALHA: último crédito reservado duas vezes"; exit 1; fi
echo "OK: reservas concorrentes sem duplicidade nem saldo negativo"

# ---------------------------------------------------------------------------
# Corrida na concessão: eventos de pagamento simultâneos
# ---------------------------------------------------------------------------
echo "== corrida na concessão"
$PSQL -c "insert into auth.users values ('00000000-0000-0000-0000-0000000000c3', '{\"business_name\":\"Corrida Pagamento\"}')" >/dev/null
BIZ=$($PSQL -c "select id from businesses where name = 'Corrida Pagamento'")
$PSQL -c "update subscriptions set pending_plan = 'essencial' where business_id = '$BIZ'" >/dev/null
C1=$($PSQL -c "select ((now() at time zone 'America/Sao_Paulo')::date - 3)")
pay_sql() { # $1 id do pagamento, $2 vencimento (data civil); próximo vencimento um mês depois
  echo "select apply_payment_event('asaas', 'confirmed', '$1', '$BIZ', 'subscription', 'essencial', 2990, null, '$2'::date, ('$2'::date + interval '1 month')::date, 'sub_RACE', now())"
}
pay_race() { # $1 e $2: ids dos pagamentos; $3: início do ciclo. Sessão 1 segura a transação por 2 s.
  $PSQL -c "begin; $(pay_sql "$1" "$3"); select pg_sleep(2); commit;" > "$DATA/p1.out" &
  local pid=$!
  sleep 0.7
  P2=$($PSQL -c "$(pay_sql "$2" "$3")")
  wait $pid
  P1=$(head -1 "$DATA/p1.out")
}
cycles() { $PSQL -c "select count(*) from credit_grants where business_id = '$BIZ' and source = 'plan_cycle'"; }

pay_race pay_RACE_1 pay_RACE_1 "$C1"
echo "mesmo pagamento: $P1 / $P2 | cotas: $(cycles)"
if [ "$P1" != "applied" ] || [ "$P2" != "duplicate" ] || [ "$(cycles)" != "1" ]; then echo "FALHA: concessão duplicada do mesmo pagamento"; exit 1; fi

C2=$($PSQL -c "select ('$C1'::date + interval '1 month')::date")
pay_race pay_RACE_2 pay_RACE_3 "$C2"
echo "mesmo ciclo, pagamentos diferentes: $P1 / $P2 | cotas: $(cycles)"
if [ "$P1" != "applied" ] || [ "$P2" != "reconcile_duplicate_cycle" ] || [ "$(cycles)" != "2" ]; then echo "FALHA: ciclo com duas cotas"; exit 1; fi
echo "OK: concessões concorrentes sem duplicidade"

# ---------------------------------------------------------------------------
# Corrida na fila de eventos: dois processadores reservam ao mesmo tempo
# ---------------------------------------------------------------------------
echo "== corrida na fila de eventos"
$PSQL -c "insert into webhook_events (provider, external_id, event_type, payload, created_at)
          select 'asaas', 'evt_race' || i, 'PAYMENT_RECEIVED', '{}', now() - interval '1 day' + make_interval(secs => i)
            from generate_series(1, 6) i" >/dev/null
# Processador 1 segura a transação da reserva por 2 s; o processador 2 reserva em paralelo (SKIP LOCKED).
$PSQL -c "begin; select string_agg(external_id, ',' order by external_id) from claim_billing_events(3) where external_id like 'evt_race%'; select pg_sleep(2); commit;" > "$DATA/q1.out" &
QPID=$!
sleep 0.7
Q2=$($PSQL -c "select string_agg(external_id, ',' order by external_id) from claim_billing_events(3) where external_id like 'evt_race%'")
wait $QPID
Q1=$(head -1 "$DATA/q1.out")
BOTH=$(printf '%s\n%s\n' "$Q1" "$Q2" | tr ',' '\n' | grep -c .)
UNIQUE=$(printf '%s\n%s\n' "$Q1" "$Q2" | tr ',' '\n' | grep . | sort -u | wc -l | tr -d ' ')
ATTEMPTS=$($PSQL -c "select string_agg(distinct attempts::text, ',') from webhook_events where external_id like 'evt_race%'")
echo "processador 1: $Q1 | processador 2: $Q2 | attempts: $ATTEMPTS"
if [ "$BOTH" != "6" ] || [ "$UNIQUE" != "6" ] || [ "$ATTEMPTS" != "1" ]; then echo "FALHA: evento reservado por dois processadores"; exit 1; fi
echo "OK: reservas concorrentes disjuntas"
