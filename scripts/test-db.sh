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
# Compra de pacotes (C4e): intenção persistente, marcador e anti-duplicidade
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/pack_purchases.sql" ]; then
  echo "== compra de pacotes"
  $PSQL -f "$ROOT/supabase/tests/pack_purchases.sql"
fi

# ---------------------------------------------------------------------------
# Retenção de cliques (LGPD, 90 dias)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/retention.sql" ]; then
  echo "== retenção de cliques"
  $PSQL -f "$ROOT/supabase/tests/retention.sql"
fi

# ---------------------------------------------------------------------------
# Ciclo de vida da assinatura (C4d)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/lifecycle.sql" ]; then
  echo "== ciclo de vida da assinatura"
  $PSQL -f "$ROOT/supabase/tests/lifecycle.sql"
fi

# ---------------------------------------------------------------------------
# Cancelamento local da assinatura (C4b-2, E7)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/cancellation.sql" ]; then
  echo "== cancelamento local da assinatura"
  $PSQL -f "$ROOT/supabase/tests/cancellation.sql"
fi

# ---------------------------------------------------------------------------
# Efetivação do cancelamento no provedor (C4b-3, E8)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/effectuate.sql" ]; then
  echo "== efetivação do cancelamento no provedor"
  $PSQL -f "$ROOT/supabase/tests/effectuate.sql"
fi

# ---------------------------------------------------------------------------
# Telas de planos e cobrança (E9): guarda da reversão, finish 'lost' com op
# 'uncertain' e descarte do checkout não concluído
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/planos.sql" ]; then
  echo "== telas de planos e cobrança"
  $PSQL -f "$ROOT/supabase/tests/planos.sql"
fi

# ---------------------------------------------------------------------------
# Limpeza LGPD (E2): purga de contas excluídas e de mensagens descartadas
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/cleanup.sql" ]; then
  echo "== limpeza LGPD"
  $PSQL -f "$ROOT/supabase/tests/cleanup.sql"
fi

# ---------------------------------------------------------------------------
# Eventos tardios de assinaturas anteriores (C4f)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/late_events.sql" ]; then
  echo "== eventos tardios de assinaturas anteriores"
  $PSQL -f "$ROOT/supabase/tests/late_events.sql"
fi

# ---------------------------------------------------------------------------
# Reativação do vínculo após pagamento tardio (E5.1, A-1 do scan 2026-12-08)
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/reactivation.sql" ]; then
  echo "== reativação do vínculo após pagamento tardio"
  $PSQL -f "$ROOT/supabase/tests/reactivation.sql"
fi

# ---------------------------------------------------------------------------
# Envio incerto: send_uncertain só sai com confirmação
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/uncertain.sql" ]; then
  echo "== envio incerto"
  $PSQL -f "$ROOT/supabase/tests/uncertain.sql"
fi

# ---------------------------------------------------------------------------
# E12v.2 (Evolution, validação): schema/RPCs, canonização, coorte, compensação
# ---------------------------------------------------------------------------
if [ -f "$ROOT/supabase/tests/e12v2.sql" ]; then
  echo "== E12v.2 evolution schema/RPCs"
  $PSQL -f "$ROOT/supabase/tests/e12v2.sql"
fi


# ---------------------------------------------------------------------------
# Corrida E12v.2: dois disparos simultâneos do mesmo negócio (try_begin_send)
# Só um despacha; o outro recebe pacing — ritmo imposto no banco (§4.8).
# ---------------------------------------------------------------------------
echo "== corrida no despacho (try_begin_send)"
$PSQL <<'SQL' >/dev/null
insert into auth.users values ('00000000-0000-0000-0000-0000000000c9', '{"business_name":"Corrida Despacho"}');
select enable_whatsapp_cohort(id, null, 'teste-corrida') from businesses where name = 'Corrida Despacho';
insert into whatsapp_connections (business_id, provider, instance_id, status, generation)
  select id, 'evolution', 'aval_' || repeat('9', 32), 'connected', 1
    from businesses where name = 'Corrida Despacho';
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente ' || n, '+552199999440' || n, now(), 'manual'
    from businesses, generate_series(1, 2) as n where name = 'Corrida Despacho';
insert into appointments (business_id, customer_id, served_at)
  select c.business_id, c.id, now() - interval '3 hours'
    from customers c join businesses b on b.id = c.business_id where b.name = 'Corrida Despacho';
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
  select a.business_id, a.id, a.customer_id, now(), 'DSPRACE' || row_number() over ()
    from appointments a join businesses b on b.id = a.business_id where b.name = 'Corrida Despacho';
select claim_message(m.id, m.business_id) from messages m
  join businesses b on b.id = m.business_id where b.name = 'Corrida Despacho';
SQL
DSP1=$($PSQL -c "select id from messages where token = 'DSPRACE1'")
DSP2=$($PSQL -c "select id from messages where token = 'DSPRACE2'")
$PSQL -c "begin; select result from try_begin_send('$DSP1', 1, 'aval_$(printf '9%.0s' {1..32})', 1); select pg_sleep(2); commit;" > "$DATA/dsp1.out" &
DSP_PID=$!
sleep 0.7
DSP_R2=$($PSQL -c "select result from try_begin_send('$DSP2', 1, 'aval_$(printf '9%.0s' {1..32})', 1)")
wait $DSP_PID
DSP_R1=$(head -1 "$DATA/dsp1.out")
echo "despacho simultâneo: $DSP_R1 / $DSP_R2"
if [ "$DSP_R1" != "ok" ] || [ "$DSP_R2" != "pacing" ]; then echo "FALHA: ritmo furado entre disparos simultâneos"; exit 1; fi
echo "OK: só um despacho simultâneo por negócio"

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

# ---------------------------------------------------------------------------
# Corrida na troca de plano (C4b-1): reversão × pagamento do novo valor × finalização da sincronização
# ---------------------------------------------------------------------------
echo "== corrida reversão × pagamento × sincronização"
$PSQL >/dev/null <<'SQL'
insert into auth.users values ('00000000-0000-0000-0000-0000000005d1', '{"business_name":"Corrida Plano"}');
insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
select id, 'asaas', 'profissional', 'cus_race_pc', 'sub_race_pc', 'active', now() from businesses where name = 'Corrida Plano';
update subscriptions set status = 'active', plan = 'profissional', billing_provider = 'asaas', provider_customer_id = 'cus_race_pc',
       provider_subscription_id = 'sub_race_pc', current_period_start = sp_midnight('2027-01-10'), current_period_end = sp_midnight('2027-02-10')
 where business_id = (select id from businesses where name = 'Corrida Plano');
create table race_pc (k text primary key, v text);
select request_plan_change((select id from businesses where name = 'Corrida Plano'), 'essencial');
insert into race_pc select 'chg', id::text from subscription_plan_changes where business_id = (select id from businesses where name = 'Corrida Plano');
insert into race_pc select 'tok1', sync_token::text from claim_plan_change_sync((select v::uuid from race_pc where k = 'chg'));
select finish_plan_change_sync((select v::uuid from race_pc where k = 'chg'), (select v::uuid from race_pc where k = 'tok1'), 2990, 'done');
SQL
BIZ="(select id from businesses where name = 'Corrida Plano')"
CHG="(select v::uuid from race_pc where k = 'chg')"
# Sessão 1: reversão + reserva da sincronização de reversão, segurando a transação por 2 s.
$PSQL -c "begin; select revert_plan_change($BIZ, $CHG); insert into race_pc select 'tok_rev', sync_token::text from claim_plan_change_sync($CHG); select pg_sleep(2); commit;" > "$DATA/r1.out" &
R1=$!
sleep 0.7
# Sessão 2: pagamento do novo valor (espera a trava de subscriptions da sessão 1).
$PSQL -c "select apply_payment_event('asaas', 'confirmed', 'pay_race_pc', $BIZ, 'subscription', 'essencial', 2990, null, '2027-02-10', '2027-03-10', 'sub_race_pc')" > "$DATA/r2.out" &
R2=$!
wait $R1
# Sessão 3: resultado da sincronização de reversão (PUT antigo) chega enquanto/depois do pagamento.
$PSQL -c "select finish_plan_change_sync($CHG, (select v::uuid from race_pc where k = 'tok_rev'), 5990, 'done')" > "$DATA/r3.out" &
R3=$!
wait $R2; wait $R3
PAYRES=$(head -1 "$DATA/r2.out"); FIN=$(head -1 "$DATA/r3.out")
STATE=$($PSQL -c "select c.status || '/' || c.sync_state || '/' || coalesce(s.pending_plan::text, '-') || '/' || s.plan
                    from subscription_plan_changes c join subscriptions s on s.business_id = c.business_id where c.id = $CHG")
GRANTS=$($PSQL -c "select count(*) from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_race_pc'")
echo "pagamento: $PAYRES | resultado da reversão: $FIN | pedido/sinc/pending/plano: $STATE | franquias: $GRANTS"
# Qualquer ordem válida: o pagamento do novo valor é aplicado com franquia e o plano aplicado prevalece.
# Se a finalização da reversão rodou antes do pagamento, ela concluiu (recorded) e o pagamento ainda é aceito? Não:
# a sessão 3 só roda depois da sessão 1; o pagamento (sessão 2) pode vencer ou perder para ela.
case "$FIN" in
  lost) # pagamento venceu: reversão superada
    [ "$PAYRES" = "applied" ] && [ "$GRANTS" = "1" ] && [ "$STATE" = "applied/pending/-/essencial" ] || { echo "FALHA: corrida (pagamento venceu)"; exit 1; } ;;
  recorded) # reversão confirmada antes do pagamento: pending_plan limpo; pagamento do novo valor vai para conciliação
    [ "$STATE" = "reverted/done/-/profissional" ] && [ "$PAYRES" = "reconcile_unexpected_plan" ] || { echo "FALHA: corrida (reversão venceu)"; exit 1; } ;;
  *) echo "FALHA: resultado inesperado da reversão: $FIN"; exit 1 ;;
esac
echo "OK: corrida reversão × pagamento × sincronização consistente"

# Reabertura manual concorrente (C4b-1): duas reaberturas e uma reserva ao mesmo tempo
echo "== corrida na reabertura da sincronização"
$PSQL >/dev/null <<'SQL'
update subscription_plan_changes set sync_locked_until = now() - interval '1 second'
 where id = (select v::uuid from race_pc where k = 'chg');
update subscription_plan_change_ops set created_at = now() - interval '2 hours' where change_id = (select v::uuid from race_pc where k = 'chg');
insert into race_pc select 'tok2', sync_token::text from claim_plan_change_sync((select v::uuid from race_pc where k = 'chg'));
select finish_plan_change_sync((select v::uuid from race_pc where k = 'chg'), (select v::uuid from race_pc where k = 'tok2'), 2990, 'done');
SQL
$PSQL -c "begin; select reopen_plan_change_sync($CHG); select pg_sleep(2); commit;" > "$DATA/o1.out" &
O1=$!
sleep 0.7
$PSQL -c "select reopen_plan_change_sync($CHG)" > "$DATA/o2.out" &
O2=$!
$PSQL -c "select status from claim_plan_change_sync($CHG)" > "$DATA/o3.out" &
O3=$!
wait $O1; wait $O2; wait $O3
RO1=$(head -1 "$DATA/o1.out"); RO2=$(head -1 "$DATA/o2.out"); RC=$(head -1 "$DATA/o3.out")
echo "reabertura 1: $RO1 | reabertura 2: $RO2 | reserva concorrente: $RC"
if [ "$RO1" != "reopened" ] || [ "$RO2" != "not_applicable" ]; then echo "FALHA: reabertura concorrente"; exit 1; fi
case "$RC" in claimed|nothing) ;; *) echo "FALHA: reserva durante reabertura: $RC"; exit 1 ;; esac
CLAIMS=$($PSQL -c "select count(*) from claim_plan_change_sync($CHG) where status = 'claimed'")
if [ "$RC" = "claimed" ] && [ "$CLAIMS" != "0" ]; then echo "FALHA: duas reservas"; exit 1; fi
echo "OK: reabertura concorrente consistente"
