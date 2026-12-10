-- Testes da efetivação do cancelamento no provedor (C4b-3, E8): claim/finish da efetivação,
-- matriz de apply_subscription_event e guarda B-2 no ramo 'restored' de apply_payment_event.
-- Rodado por scripts/test-db.sh (seção após o cancelamento local).
--
-- Nota de isolamento: as fixtures usam negócios próprios ('Efec A'...'Efec Q') e ids de provedor
-- próprios ('sub_efec_*', 'pay_efec_*') — nenhum arquivo anterior grava cancel_at,
-- cancel_provider_confirmed_at nem a trava de efetivação. O lifecycle não é rodado aqui.
create function pg_temp.check(label text, ok boolean) returns void language plpgsql as $$
begin
  if not coalesce(ok, false) then raise exception 'FALHA: %', label; end if;
  raise notice 'ok: %', label;
end $$;
create function pg_temp.expect_error(label text, stmt text, code text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FALHA: deveria falhar: %', label;
exception
  when others then
    if sqlstate <> code then raise exception 'FALHA: % (esperado %, veio % — %)', label, code, sqlstate, sqlerrm; end if;
    raise notice 'ok (recusado %): %', code, label;
end $$;
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Efec ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.ops(tag text) returns bigint language sql stable as $$
  select count(*) from subscription_cancellation_ops where business_id = pg_temp.biz($1) $$;
create function pg_temp.ts(d date) returns timestamptz language sql stable as $$ select sp_midnight($1) $$;
-- Evento de assinatura como o processador (C3c) chama, para a assinatura VIGENTE do negócio
create function pg_temp.sev(tag text, event text, subid text, pstatus text default null, pend date default null) returns text
  language sql as $$
  select apply_subscription_event('asaas', event, subid, pg_temp.biz($1), pstatus, pend, now()) $$;
create function pg_temp.paystatus(pid text) returns text language sql stable as $$
  select status::text from payments where provider_payment_id = $1 $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-000000000e01', '{"business_name":"Efec A"}'),
  ('00000000-0000-0000-0000-000000000e02', '{"business_name":"Efec B"}'),
  ('00000000-0000-0000-0000-000000000e03', '{"business_name":"Efec C"}'),
  ('00000000-0000-0000-0000-000000000e04', '{"business_name":"Efec D"}'),
  ('00000000-0000-0000-0000-000000000e05', '{"business_name":"Efec E"}'),
  ('00000000-0000-0000-0000-000000000e06', '{"business_name":"Efec F"}'),
  ('00000000-0000-0000-0000-000000000e07', '{"business_name":"Efec G"}'),
  ('00000000-0000-0000-0000-000000000e08', '{"business_name":"Efec H"}'),
  ('00000000-0000-0000-0000-000000000e09', '{"business_name":"Efec I"}'),
  ('00000000-0000-0000-0000-000000000e0a', '{"business_name":"Efec J"}'),
  ('00000000-0000-0000-0000-000000000e0b', '{"business_name":"Efec K"}'),
  ('00000000-0000-0000-0000-000000000e0c', '{"business_name":"Efec L"}'),
  ('00000000-0000-0000-0000-000000000e0d', '{"business_name":"Efec M"}'),
  ('00000000-0000-0000-0000-000000000e0e', '{"business_name":"Efec N"}'),
  ('00000000-0000-0000-0000-000000000e0f', '{"business_name":"Efec O"}'),
  ('00000000-0000-0000-0000-000000000e10', '{"business_name":"Efec P"}'),
  ('00000000-0000-0000-0000-000000000e11', '{"business_name":"Efec Q"}');
-- Ciclo vigente: começou há 10 dias, termina daqui a 20 dias (cancel_at natural = hoje + 20)
do $$
declare t text;
begin
  foreach t in array array['A', 'B', 'C', 'D', 'E', 'F', 'I', 'J', 'K', 'L', 'M', 'O', 'P', 'Q'] loop
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
    values (pg_temp.biz(t), 'asaas', 'essencial', 'cus_efec_' || t, 'sub_efec_' || t, 'active', now());
    update subscriptions set status = 'active', plan = 'essencial', billing_provider = 'asaas',
           provider_customer_id = 'cus_efec_' || t, provider_subscription_id = 'sub_efec_' || t,
           current_period_start = pg_temp.ts(current_date - 10), current_period_end = pg_temp.ts(current_date + 20)
     where business_id = pg_temp.biz(t);
  end loop;
end $$;
-- A: pedido pendente sem confirmação → effectuate
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20 where business_id = pg_temp.biz('A');
-- B: pedido revertido com flag → cleanup (com op 'effectuate' done anterior, com as removidas no detail)
update subscriptions set cancel_provider_confirmed_at = now() - interval '1 hour' where business_id = pg_temp.biz('B');
insert into subscription_cancellation_ops (business_id, provider_subscription_id, kind, cancel_at, outcome, detail)
values (pg_temp.biz('B'), 'sub_efec_B', 'effectuate', current_date + 20, 'done',
        ('{"direction":"effectuate","provider_end_date":"' || (current_date + 19)::text ||
         '","deleted":[{"id":"pay_efec_B1","due_date":"' || (current_date + 20)::text || '"}]}')::jsonb);
-- C: pedido + flag → já efetivado (nada a fazer)
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20,
       cancel_provider_confirmed_at = now() - interval '1 hour' where business_id = pg_temp.biz('C');
-- E: cancelada localmente com pedido pendente (M-1 da auditoria E7: tolerância cancelou sem confirmar)
update subscriptions set status = 'canceled', canceled_at = now(), cancel_requested_at = now(),
       cancel_at = current_date + 20 where business_id = pg_temp.biz('E');
-- F: pedido pendente com trava vigente de outra execução → in_progress
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20,
       cancel_effectuate_locked_until = now() + interval '60 seconds',
       cancel_effectuate_token = 'tok_efec_F' where business_id = pg_temp.biz('F');
-- G: pedido sem vínculo no provedor → nothing
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20 where business_id = pg_temp.biz('G');
-- H: trialing com pedido forçado (defensivo: o pedido exige active/past_due)
update subscriptions set status = 'trialing', cancel_requested_at = now(), cancel_at = current_date + 20
 where business_id = pg_temp.biz('H');
-- I: pedido pendente (para os testes de finish: token errado, direção mudada, trava vencida)
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20 where business_id = pg_temp.biz('I');
-- J: pedido revertido com flag (para os testes de finish da cleanup)
update subscriptions set cancel_provider_confirmed_at = now() - interval '1 hour' where business_id = pg_temp.biz('J');
-- L: pedido pendente sem confirmação (matriz de eventos)
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20 where business_id = pg_temp.biz('L');
-- M: pedido pendente COM confirmação (matriz de eventos)
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20,
       cancel_provider_confirmed_at = now() - interval '1 hour' where business_id = pg_temp.biz('M');
-- N: já cancelada (matriz de eventos)
update subscriptions set status = 'canceled', canceled_at = now() where business_id = pg_temp.biz('N');
insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
values (pg_temp.biz('N'), 'asaas', 'essencial', 'cus_efec_N', 'sub_efec_N', 'active', now());
update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_efec_N',
       provider_subscription_id = 'sub_efec_N' where business_id = pg_temp.biz('N');
-- O: vigente + assinatura anterior encerrada (matriz histórica)
insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at, ended_at)
values (pg_temp.biz('O'), 'asaas', 'essencial', 'cus_efec_O', 'sub_efec_HIST', 'ended', pg_temp.ts(current_date - 60), pg_temp.ts(current_date - 10));
-- P/Q: cobrança vencida removida (para o B-2: restore de conta excluída vs controle)
insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, period_start, period_end)
values (pg_temp.biz('P'), 'asaas', 'pay_efec_P1', 'subscription', 'essencial', 2990, 'canceled',
        pg_temp.ts(current_date - 5), pg_temp.ts(((current_date - 5) + interval '1 month')::date)),
       (pg_temp.biz('Q'), 'asaas', 'pay_efec_Q1', 'subscription', 'essencial', 2990, 'canceled',
        pg_temp.ts(current_date - 5), pg_temp.ts(((current_date - 5) + interval '1 month')::date));
update businesses set deleted_at = now() where id = pg_temp.biz('P');

set role service_role;

-- ================================================================ claim
select pg_temp.check('A: claim ok/effectuate, cancel_at = hoje+20, status active',
  (select status = 'ok' and direction = 'effectuate' and cancel_at = (current_date + 20)::text
          and token is not null and subscription_status = 'active' and provider_subscription_id = 'sub_efec_A'
     from claim_cancel_effectuation(pg_temp.biz('A'))) is true);
-- A ficou travada pelo claim acima (120 s): limpar a trava para o teste de finish
update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null
 where business_id = pg_temp.biz('A');
select pg_temp.check('B: claim ok/cleanup, com o detail da efetivação anterior (removidas)',
  (select status = 'ok' and direction = 'cleanup' and cancel_at is null
          and detail -> 'deleted' -> 0 ->> 'id' = 'pay_efec_B1'
     from claim_cancel_effectuation(pg_temp.biz('B'))) is true);
update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null
 where business_id = pg_temp.biz('B');
select pg_temp.check('C: pedido + flag → nothing (a finalização é do lifecycle)',
  (select status from claim_cancel_effectuation(pg_temp.biz('C'))) = 'nothing');
select pg_temp.check('D: sem pedido nem flag → nothing',
  (select status from claim_cancel_effectuation(pg_temp.biz('D'))) = 'nothing');
select pg_temp.check('E: cancelada com pedido pendente (M-1) → ok/effectuate, status canceled',
  (select status = 'ok' and direction = 'effectuate' and subscription_status = 'canceled'
     from claim_cancel_effectuation(pg_temp.biz('E'))) is true);
update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null
 where business_id = pg_temp.biz('E');
select pg_temp.check('F: trava vigente → in_progress',
  (select status from claim_cancel_effectuation(pg_temp.biz('F'))) = 'in_progress');
select pg_temp.check('G: pedido sem vínculo no provedor → nothing',
  (select status from claim_cancel_effectuation(pg_temp.biz('G'))) = 'nothing');
select pg_temp.check('H: trialing com pedido forçado → nothing (defensivo)',
  (select status from claim_cancel_effectuation(pg_temp.biz('H'))) = 'nothing');
select pg_temp.expect_error('claim com lease inválido → erro',
  $q$select * from claim_cancel_effectuation(pg_temp.biz('A'), 5)$q$, '22023');
select pg_temp.expect_error('finish com outcome inválido → erro',
  $q$select finish_cancel_effectuation(pg_temp.biz('A'), 'x', 'effectuate', 'refused')$q$, '22023');

-- ================================================================ finish
-- A: claim + finish done effectuate → flag gravado, op com detail
do $$
declare
  r record;
  f text;
begin
  select * into r from claim_cancel_effectuation(pg_temp.biz('A'));
  perform pg_temp.check('A: claim para o finish', r.status = 'ok' and r.direction = 'effectuate');
  f := finish_cancel_effectuation(pg_temp.biz('A'), r.token, 'effectuate', 'done', null,
        ('{"direction":"effectuate","provider_end_date":"' || (current_date + 19)::text ||
         '","deleted":[{"id":"pay_efec_A1","due_date":"' || (current_date + 20)::text || '"}]}')::jsonb);
  perform pg_temp.check('A: finish done → recorded', f = 'recorded');
  perform pg_temp.check('A: flag gravado', (pg_temp.sub('A')).cancel_provider_confirmed_at is not null);
  perform pg_temp.check('A: op effectuate done com detail',
    exists (select 1 from subscription_cancellation_ops
             where business_id = pg_temp.biz('A') and kind = 'effectuate' and outcome = 'done'
               and detail -> 'deleted' -> 0 ->> 'id' = 'pay_efec_A1'));
  perform pg_temp.check('A: trava liberada', (pg_temp.sub('A')).cancel_effectuate_locked_until is null
    and (pg_temp.sub('A')).cancel_effectuate_token is null);
end $$;
select pg_temp.check('A: pedido + flag → claim nothing',
  (select status from claim_cancel_effectuation(pg_temp.biz('A'))) = 'nothing');
-- I: token errado → lost, sem op, flag intacto
do $$
declare
  r record;
  f text;
begin
  select * into r from claim_cancel_effectuation(pg_temp.biz('I'));
  perform pg_temp.check('I: claim ok', r.status = 'ok' and r.token is not null);
  f := finish_cancel_effectuation(pg_temp.biz('I'), 'token-errado', 'effectuate', 'done', null, null);
  perform pg_temp.check('I: token errado → lost', f = 'lost');
  perform pg_temp.check('I: sem op registrada', pg_temp.ops('I') = 0);
  perform pg_temp.check('I: flag continua nulo', (pg_temp.sub('I')).cancel_provider_confirmed_at is null);
  perform pg_temp.check('I: trava continua vigente (lost não libera)',
    (pg_temp.sub('I')).cancel_effectuate_locked_until > now());
end $$;
-- I: direção mudou entre claim e finish (reversão no meio) → lost
do $$
declare
  r record;
  f text;
begin
  -- trava vencida manualmente (o claim anterior deixou a trava; o prazo é 120 s)
  update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second'
   where business_id = pg_temp.biz('I');
  select * into r from claim_cancel_effectuation(pg_temp.biz('I'));
  perform pg_temp.check('I: segundo claim ok após a trava vencer', r.status = 'ok');
  -- reversão entre o claim e o finish
  update subscriptions set cancel_requested_at = null, cancel_at = null where business_id = pg_temp.biz('I');
  f := finish_cancel_effectuation(pg_temp.biz('I'), r.token, 'effectuate', 'done', null, null);
  perform pg_temp.check('I: pedido sumiu entre claim e finish → lost', f = 'lost');
  -- E9: o 'lost' por mudança de direção registra op 'uncertain' (antes era silencioso)
  perform pg_temp.check('I: op uncertain registrada', pg_temp.ops('I') = 1
    and exists (select 1 from subscription_cancellation_ops
                 where business_id = pg_temp.biz('I') and outcome = 'uncertain'
                   and error like '%direção mudou%'));
  perform pg_temp.check('I: trava liberada',
    (pg_temp.sub('I')).cancel_effectuate_locked_until is null
    and (pg_temp.sub('I')).cancel_effectuate_token is null);
end $$;
-- I: trava vencida → lost (fencing por prazo)
do $$
declare
  r record;
  f text;
begin
  update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20,
         cancel_effectuate_locked_until = null, cancel_effectuate_token = null
   where business_id = pg_temp.biz('I');
  select * into r from claim_cancel_effectuation(pg_temp.biz('I'));
  perform pg_temp.check('I: terceiro claim ok', r.status = 'ok');
  update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second'
   where business_id = pg_temp.biz('I');
  f := finish_cancel_effectuation(pg_temp.biz('I'), r.token, 'effectuate', 'done', null, null);
  perform pg_temp.check('I: trava vencida → lost', f = 'lost');
end $$;
-- J: cleanup uncertain não move o flag e libera a trava; depois done limpa o flag
do $$
declare
  r record;
  f text;
begin
  select * into r from claim_cancel_effectuation(pg_temp.biz('J'));
  perform pg_temp.check('J: claim ok/cleanup', r.status = 'ok' and r.direction = 'cleanup');
  f := finish_cancel_effectuation(pg_temp.biz('J'), r.token, 'cleanup', 'uncertain', 'timeout', null);
  perform pg_temp.check('J: finish uncertain → recorded', f = 'recorded');
  perform pg_temp.check('J: flag mantido após uncertain', (pg_temp.sub('J')).cancel_provider_confirmed_at is not null);
  perform pg_temp.check('J: op uncertain registrada',
    exists (select 1 from subscription_cancellation_ops
             where business_id = pg_temp.biz('J') and kind = 'effectuate' and outcome = 'uncertain'));
  select * into r from claim_cancel_effectuation(pg_temp.biz('J'));
  perform pg_temp.check('J: novo claim ok após uncertain (trava liberada)', r.status = 'ok');
  f := finish_cancel_effectuation(pg_temp.biz('J'), r.token, 'cleanup', 'done', null,
        '{"direction":"cleanup","restored":["pay_efec_J1"],"skipped":[],"end_date_cleared":true}'::jsonb);
  perform pg_temp.check('J: finish done → recorded', f = 'recorded');
  perform pg_temp.check('J: flag limpo após cleanup done', (pg_temp.sub('J')).cancel_provider_confirmed_at is null);
end $$;
select pg_temp.check('J: sem pedido nem flag → claim nothing',
  (select status from claim_cancel_effectuation(pg_temp.biz('J'))) = 'nothing');
-- F: trava vencida manualmente → claim volta a funcionar
update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second'
 where business_id = pg_temp.biz('F');
select pg_temp.check('F: trava vencida → claim ok',
  (select status = 'ok' and direction = 'effectuate' from claim_cancel_effectuation(pg_temp.biz('F'))) is true);

-- ================================================================ apply_subscription_event
-- K: ativa, sem pedido, sem flag
select pg_temp.check('K: created da vigente → applied',
  pg_temp.sev('K', 'created', 'sub_efec_K') = 'applied');
select pg_temp.check('K: updated ativa sem fim → applied (fim esperado null)',
  pg_temp.sev('K', 'updated', 'sub_efec_K', 'active', null) = 'applied');
select pg_temp.check('K: updated ativa com fim estranho → reconcile_enddate_mismatch',
  pg_temp.sev('K', 'updated', 'sub_efec_K', 'active', current_date + 5) = 'reconcile_enddate_mismatch');
select pg_temp.check('K: updated inativa → reconcile_provider_inactive',
  pg_temp.sev('K', 'updated', 'sub_efec_K', 'inactive', null) = 'reconcile_provider_inactive');
select pg_temp.check('K: updated expirada → reconcile_provider_inactive',
  pg_temp.sev('K', 'updated', 'sub_efec_K', 'expired', null) = 'reconcile_provider_inactive');
select pg_temp.check('K: updated removida → reconcile_provider_deleted',
  pg_temp.sev('K', 'updated', 'sub_efec_K', 'deleted', null) = 'reconcile_provider_deleted');
select pg_temp.check('K: inactivated com assinatura ativa de novo → ignored_stale',
  pg_temp.sev('K', 'inactivated', 'sub_efec_K', 'active', null) = 'ignored_stale');
select pg_temp.check('K: inactivated inativa → reconcile_provider_inactive',
  pg_temp.sev('K', 'inactivated', 'sub_efec_K', 'inactive', null) = 'reconcile_provider_inactive');
select pg_temp.check('K: deleted da vigente ativa → reconcile_provider_deleted',
  pg_temp.sev('K', 'deleted', 'sub_efec_K') = 'reconcile_provider_deleted');
select pg_temp.check('K: assinatura desconhecida → rejected_subscription',
  pg_temp.sev('K', 'created', 'sub_efec_DESCONHECIDA') = 'rejected_subscription');
select pg_temp.check('K: provedor divergente → rejected_provider',
  apply_subscription_event('outro', 'created', 'sub_efec_K', pg_temp.biz('K'), null, null, now()) = 'rejected_provider');
select pg_temp.expect_error('K: updated sem estado lido → erro',
  $q$select apply_subscription_event('asaas','updated','sub_efec_K', pg_temp.biz('K'), null, null, now())$q$, '22023');
select pg_temp.check('negócio desconhecido → rejected_unknown_business',
  apply_subscription_event('asaas', 'created', 'sub_efec_K', '00000000-0000-0000-0000-000000000000', null, null, now()) = 'rejected_unknown_business');
-- L: pedido pendente sem confirmação (efetivação pendente — o job é a autoridade do fim)
select pg_temp.check('L: updated ativa sem fim → applied (efetivação pendente)',
  pg_temp.sev('L', 'updated', 'sub_efec_L', 'active', null) = 'applied');
select pg_temp.check('L: updated ativa com o fim do pedido → applied',
  pg_temp.sev('L', 'updated', 'sub_efec_L', 'active', current_date + 19) = 'applied');
select pg_temp.check('L: inactivated inativa → reconcile_provider_inactive (flag ainda nulo)',
  pg_temp.sev('L', 'inactivated', 'sub_efec_L', 'inactive', null) = 'reconcile_provider_inactive');
select pg_temp.check('L: deleted da vigente → reconcile_provider_deleted',
  pg_temp.sev('L', 'deleted', 'sub_efec_L') = 'reconcile_provider_deleted');
-- M: pedido pendente COM confirmação (fim esperado = cancel_at − 1)
select pg_temp.check('M: updated ativa com o fim do pedido → applied',
  pg_temp.sev('M', 'updated', 'sub_efec_M', 'active', current_date + 19) = 'applied');
select pg_temp.check('M: updated ativa sem fim → reconcile_enddate_mismatch',
  pg_temp.sev('M', 'updated', 'sub_efec_M', 'active', null) = 'reconcile_enddate_mismatch');
select pg_temp.check('M: updated inativa → applied (consequência esperada do próprio endDate)',
  pg_temp.sev('M', 'updated', 'sub_efec_M', 'inactive', null) = 'applied');
select pg_temp.check('M: inactivated inativa → applied',
  pg_temp.sev('M', 'inactivated', 'sub_efec_M', 'inactive', null) = 'applied');
-- N: já cancelada (local terminal)
select pg_temp.check('N: updated ativa → applied (local terminal)',
  pg_temp.sev('N', 'updated', 'sub_efec_N', 'active', null) = 'applied');
select pg_temp.check('N: deleted → applied',
  pg_temp.sev('N', 'deleted', 'sub_efec_N') = 'applied');
select pg_temp.check('N: inactivated inativa → applied',
  pg_temp.sev('N', 'inactivated', 'sub_efec_N', 'inactive', null) = 'applied');
-- O: assinatura anterior (histórico) — a vigente nunca é tocada
select pg_temp.check('O: deleted da anterior → applied',
  pg_temp.sev('O', 'deleted', 'sub_efec_HIST') = 'applied');
select pg_temp.check('O: updated da anterior → reconcile_historical_subscription',
  pg_temp.sev('O', 'updated', 'sub_efec_HIST', 'active', null) = 'reconcile_historical_subscription');
select pg_temp.check('O: created da anterior → reconcile_historical_subscription',
  pg_temp.sev('O', 'created', 'sub_efec_HIST') = 'reconcile_historical_subscription');
select pg_temp.check('O: vigente intocada pelos eventos da anterior',
  (pg_temp.sub('O')).provider_subscription_id = 'sub_efec_O' and (pg_temp.sub('O')).status = 'active');

-- ================================================================ B-2 (auditoria E7)
-- P: conta excluída — cobrança vencida restaurada volta 'overdue', mas a assinatura NÃO vira past_due
select pg_temp.check('P: restore de conta excluída → applied',
  apply_payment_event('asaas', 'restored', 'pay_efec_P1', pg_temp.biz('P'), 'subscription', 'essencial', 2990, null,
                      current_date - 5, ((current_date - 5) + interval '1 month')::date, 'sub_efec_P', now()) = 'applied');
select pg_temp.check('P: cobrança restaurada como overdue (B-2: o restore continua)',
  pg_temp.paystatus('pay_efec_P1') = 'overdue');
select pg_temp.check('P: assinatura de conta excluída segue active (B-2: sem transição para past_due)',
  (pg_temp.sub('P')).status = 'active');
-- Q: controle — mesma situação sem deleted_at → past_due
select pg_temp.check('Q: restore → applied',
  apply_payment_event('asaas', 'restored', 'pay_efec_Q1', pg_temp.biz('Q'), 'subscription', 'essencial', 2990, null,
                      current_date - 5, ((current_date - 5) + interval '1 month')::date, 'sub_efec_Q', now()) = 'applied');
select pg_temp.check('Q: cobrança restaurada como overdue',
  pg_temp.paystatus('pay_efec_Q1') = 'overdue');
select pg_temp.check('Q: assinatura vira past_due (controle)',
  (pg_temp.sub('Q')).status = 'past_due');

-- ================================================================ permissões
reset role;
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000e01';
select pg_temp.expect_error('dono não reserva efetivação',
  $q$select * from claim_cancel_effectuation(pg_temp.biz('A'))$q$, '42501');
select pg_temp.expect_error('dono não registra efetivação',
  $q$select finish_cancel_effectuation(pg_temp.biz('A'), 'x', 'effectuate', 'done')$q$, '42501');
select pg_temp.expect_error('dono não decide evento de assinatura',
  $q$select apply_subscription_event('asaas','created','sub_efec_K', pg_temp.biz('K'), null, null, now())$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não reserva efetivação',
  $q$select * from claim_cancel_effectuation(pg_temp.biz('A'))$q$, '42501');
reset role;
