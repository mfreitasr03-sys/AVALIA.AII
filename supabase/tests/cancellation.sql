-- Testes do cancelamento local da assinatura (C4b-2, E7): pedido, reversão, finalização
-- pelo ciclo de vida, guardas M-1/M-2, regra cancel_at em apply_payment_event e ramo 'restored'.
-- Rodado por scripts/test-db.sh (seção após o ciclo de vida).
--
-- Nota de isolamento: run_subscription_lifecycle() é GLOBAL. As únicas assinaturas que satisfazem
-- o critério de finalização do cancelamento (pedido + provedor confirmado + cancel_at alcançado)
-- são as fixtures deste arquivo — nenhum arquivo anterior grava cancel_at nem
-- cancel_provider_confirmed_at. O critério de tolerância só é satisfeito pela fixture J (as
-- demais past_due com tolerância vencida foram normalizadas pelo lifecycle.sql). Por isso as
-- contagens da varredura única deste arquivo são assertivas; billing_rows_ended NÃO é assertado
-- em valor exato (o saneamento pode encerrar linhas de checkouts anteriores cuja reserva venceu).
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
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Canc ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.ops(tag text) returns bigint language sql stable as $$
  select count(*) from subscription_cancellation_ops where business_id = pg_temp.biz($1) $$;
create function pg_temp.ts(d date) returns timestamptz language sql stable as $$ select sp_midnight($1) $$;
-- Evento normalizado como o processador (C3c) chama, para a assinatura VIGENTE do negócio
create function pg_temp.ev(tag text, event text, pid text, plan text default 'essencial', amount int default 2990,
                           pdue date default null, pnext date default null, subid text default null) returns text
  language sql as $$
  select apply_payment_event('asaas', event, pid, pg_temp.biz($1), 'subscription', plan::plan_t, amount, null,
                             pdue, pnext, coalesce(subid, 'sub_canc_' || $1), now()) $$;
create function pg_temp.paystatus(pid text) returns text language sql stable as $$
  select status::text from payments where provider_payment_id = $1 $$;
create function pg_temp.grants(pid text) returns bigint language sql stable as $$
  select count(*) from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1 $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-000000000ca1', '{"business_name":"Canc A"}'),
  ('00000000-0000-0000-0000-000000000ca2', '{"business_name":"Canc B"}'),
  ('00000000-0000-0000-0000-000000000ca3', '{"business_name":"Canc C"}'),
  ('00000000-0000-0000-0000-000000000ca4', '{"business_name":"Canc D"}'),
  ('00000000-0000-0000-0000-000000000ca5', '{"business_name":"Canc E"}'),
  ('00000000-0000-0000-0000-000000000ca6', '{"business_name":"Canc F"}'),
  ('00000000-0000-0000-0000-000000000ca7', '{"business_name":"Canc G"}'),
  ('00000000-0000-0000-0000-000000000ca8', '{"business_name":"Canc H"}'),
  ('00000000-0000-0000-0000-000000000ca9', '{"business_name":"Canc I"}'),
  ('00000000-0000-0000-0000-000000000caa', '{"business_name":"Canc J"}'),
  ('00000000-0000-0000-0000-000000000cab', '{"business_name":"Canc K"}'),
  ('00000000-0000-0000-0000-000000000cac', '{"business_name":"Canc L"}'),
  ('00000000-0000-0000-0000-000000000cad', '{"business_name":"Canc M"}'),
  ('00000000-0000-0000-0000-000000000cae', '{"business_name":"Canc N"}'),
  ('00000000-0000-0000-0000-000000000caf', '{"business_name":"Canc O"}'),
  ('00000000-0000-0000-0000-000000000cb0', '{"business_name":"Canc P"}'),
  ('00000000-0000-0000-0000-000000000cb1', '{"business_name":"Canc Q"}');
-- Ciclo vigente: começou há 10 dias, termina daqui a 20 dias (cancel_at natural = hoje + 20)
do $$
declare t text; p plan_t;
begin
  foreach t in array array['A', 'B', 'E', 'F', 'G', 'H', 'I', 'L', 'M', 'N', 'O', 'Q'] loop
    p := case when t in ('B', 'F') then 'profissional' else 'essencial' end;
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
    values (pg_temp.biz(t), 'asaas', p, 'cus_canc_' || t, 'sub_canc_' || t, 'active', now());
    update subscriptions set status = 'active', plan = p, billing_provider = 'asaas', provider_customer_id = 'cus_canc_' || t,
           provider_subscription_id = 'sub_canc_' || t,
           current_period_start = pg_temp.ts(current_date - 10), current_period_end = pg_temp.ts(current_date + 20)
     where business_id = pg_temp.biz(t);
  end loop;
end $$;
-- C: trialing com trial vigente; D: ativa sem vínculo no provedor; E: ativa com pedido já registrado
update subscriptions set status = 'active', plan = 'essencial' where business_id = pg_temp.biz('D');
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20 where business_id = pg_temp.biz('E');
-- J: ativa (o pedido de troca é criado ainda ativa, antes de ir para past_due)
update subscriptions set status = 'active', plan = 'essencial', billing_provider = 'asaas',
       provider_customer_id = 'cus_canc_J', provider_subscription_id = 'sub_canc_J',
       current_period_start = pg_temp.ts(current_date - 10), current_period_end = pg_temp.ts(current_date + 20)
 where business_id = pg_temp.biz('J');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at)
  values (pg_temp.biz('J'), 'asaas', 'essencial', 'active', 'cus_canc_J', 'sub_canc_J', now());
-- K: já canceled, com vínculo (para o M-1)
update subscriptions set status = 'canceled', plan = 'essencial', canceled_at = now(),
       provider_customer_id = 'cus_canc_K', provider_subscription_id = 'sub_canc_K'
 where business_id = pg_temp.biz('K');
-- P: vigente profissional + assinatura anterior encerrada com pagamento cancelado (para o 'restored' histórico)
update subscriptions set status = 'active', plan = 'profissional', billing_provider = 'asaas',
       provider_customer_id = 'cus_canc_P', provider_subscription_id = 'sub_canc_P_NEW',
       current_period_start = pg_temp.ts(current_date - 10), current_period_end = pg_temp.ts(current_date + 20)
 where business_id = pg_temp.biz('P');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at, ended_at)
values (pg_temp.biz('P'), 'asaas', 'essencial', 'ended', 'cus_canc_P', 'sub_canc_P_OLD', pg_temp.ts(current_date - 60), pg_temp.ts(current_date - 10)),
       (pg_temp.biz('P'), 'asaas', 'profissional', 'active', 'cus_canc_P', 'sub_canc_P_NEW', pg_temp.ts(current_date - 10), null);
insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, period_start, period_end)
values (pg_temp.biz('P'), 'asaas', 'pay_canc_P_OLD', 'subscription', 'essencial', 2990, 'canceled',
        pg_temp.ts(current_date - 40), pg_temp.ts(current_date - 10));

set role service_role;
create temp table req (tag text, status text, cancel_at date);
grant all on req to service_role;
create function pg_temp.req(tag text) returns void language sql as $$
  insert into req select $1, x.* from request_subscription_cancellation(pg_temp.biz($1)) x $$;
create function pg_temp.last(tag text) returns req language sql stable as $$ select * from req where req.tag = $1 order by ctid desc limit 1 $$;

-- ================================================================ pedido
select pg_temp.req('C');
select pg_temp.check('trialing → not_active, nada gravado',
  (pg_temp.last('C')).status = 'not_active' and (pg_temp.sub('C')).cancel_requested_at is null and pg_temp.ops('C') = 0);
select pg_temp.req('D');
select pg_temp.check('ativa sem vínculo → not_linked, nada gravado',
  (pg_temp.last('D')).status = 'not_linked' and (pg_temp.sub('D')).cancel_requested_at is null and pg_temp.ops('D') = 0);
select pg_temp.req('E');
select pg_temp.check('pedido já existente → duplicate, com o mesmo cancel_at',
  (pg_temp.last('E')).status = 'duplicate' and (pg_temp.last('E')).cancel_at = current_date + 20 and pg_temp.ops('E') = 0);
select pg_temp.req('A');
select pg_temp.check('ativa → ok, cancel_at = fim do ciclo pago (hoje + 20)',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.last('A')).cancel_at = current_date + 20);
select pg_temp.check('A: pedido + cancel_at gravados; plano e período intactos (envio continua no período pago)',
  (pg_temp.sub('A')).cancel_requested_at is not null and (pg_temp.sub('A')).cancel_at = current_date + 20
  and (pg_temp.sub('A')).status = 'active' and (pg_temp.sub('A')).plan = 'essencial');
select pg_temp.check('A: op request/ok registrada no histórico',
  (select count(*) from subscription_cancellation_ops where business_id = pg_temp.biz('A') and kind = 'request' and outcome = 'ok') = 1);
select pg_temp.req('A');
select pg_temp.check('pedido repetido → duplicate, sem nova op',
  (pg_temp.last('A')).status = 'duplicate' and (pg_temp.last('A')).cancel_at = current_date + 20 and pg_temp.ops('A') = 1);
select pg_temp.check('negócio desconhecido → unknown_business',
  (select status from request_subscription_cancellation('00000000-0000-0000-0000-00000000ffff')) = 'unknown_business');

-- ================================================================ reversão
select pg_temp.req('B');
select pg_temp.check('B: pedido ok', (pg_temp.last('B')).status = 'ok' and (pg_temp.last('B')).cancel_at = current_date + 20);
-- Simula a E8 (efetivação no provedor) para testar que a reversão MANTÉM o flag de confirmação
update subscriptions set cancel_provider_confirmed_at = now() where business_id = pg_temp.biz('B');
select pg_temp.check('reversão sem pedido → not_requested',
  revert_subscription_cancellation(pg_temp.biz('C')) = 'not_requested');
-- Chamada e verificação em instruções separadas: a subconsulta não enxergaria o efeito da
-- própria chamada (snapshot do início da instrução).
create temp table rv (v text);
grant all on rv to service_role;
insert into rv select revert_subscription_cancellation(pg_temp.biz('B'));
select pg_temp.check('reversão de B → ok; pedido e cancel_at limpos; confirmação do provedor MANTIDA (E8 limpa o endDate)',
  (select v from rv) = 'ok'
  and (pg_temp.sub('B')).cancel_requested_at is null and (pg_temp.sub('B')).cancel_at is null
  and (pg_temp.sub('B')).cancel_provider_confirmed_at is not null);
select pg_temp.check('B: op revert/ok registrada',
  (select count(*) from subscription_cancellation_ops where business_id = pg_temp.biz('B') and kind = 'revert' and outcome = 'ok') = 1);
select pg_temp.check('segunda reversão → not_requested (idempotente)',
  revert_subscription_cancellation(pg_temp.biz('B')) = 'not_requested');
select pg_temp.req('B');
select pg_temp.check('novo pedido após reversão → ok (o ciclo recomeça)',
  (pg_temp.last('B')).status = 'ok');
select pg_temp.check('reversão de negócio desconhecido → unknown_business',
  revert_subscription_cancellation('00000000-0000-0000-0000-00000000ffff') = 'unknown_business');

-- ================================================================ M-2: troca de plano bloqueada com cancelamento pedido
select pg_temp.check('F: troca de plano agendada antes do cancelamento',
  (select status from request_plan_change(pg_temp.biz('F'), 'essencial', true)) = 'ok');
select pg_temp.req('F');
select pg_temp.check('F: pedido de cancelamento ok', (pg_temp.last('F')).status = 'ok');
create temp table cl (status text, token uuid, sub text, target int, kind text);
grant all on cl to service_role;
insert into cl select * from claim_plan_change_sync((select id from subscription_plan_changes where business_id = pg_temp.biz('F')));
select pg_temp.check('M-2: claim da troca com cancelamento pedido → nothing (sem PUT no provedor)',
  (select status from cl) = 'nothing' and (select token from cl) is null);
-- A reversão do cancelamento destrava a sincronização (o pedido de troca retoma)
select pg_temp.check('F: reversão do cancelamento → ok',
  revert_subscription_cancellation(pg_temp.biz('F')) = 'ok');
truncate cl; insert into cl select * from claim_plan_change_sync((select id from subscription_plan_changes where business_id = pg_temp.biz('F')));
select pg_temp.check('F: após a reversão, o claim volta a reservar a troca',
  (select status from cl) = 'claimed' and (select token from cl) is not null);
-- Re-pede o cancelamento para a finalização (o pedido de troca segue aberto e será abandonado)
select pg_temp.req('F');
select pg_temp.check('F: novo pedido de cancelamento ok', (pg_temp.last('F')).status = 'ok');

-- ================================================================ regra cancel_at em apply_payment_event
-- L: pagamento do ciclo que começa EM cancel_at (hoje + 20) → conciliação, sem cota, sem avanço
select pg_temp.req('L');
select pg_temp.check('L: pedido ok', (pg_temp.last('L')).status = 'ok');
select pg_temp.check('L: pagamento do ciclo iniciado em cancel_at → reconcile_payment_after_cancel',
  pg_temp.ev('L', 'confirmed', 'pay_canc_L1', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'reconcile_payment_after_cancel');
select pg_temp.check('L: fato registrado como pago, sem concessão e sem avanço de período',
  pg_temp.paystatus('pay_canc_L1') = 'paid' and pg_temp.grants('pay_canc_L1') = 0
  and (pg_temp.sub('L')).status = 'active' and (pg_temp.sub('L')).current_period_end = pg_temp.ts(current_date + 20));
-- M: pagamento do ciclo vigente (antes de cancel_at) → aplicado normalmente, com cota
select pg_temp.req('M');
select pg_temp.check('M: pagamento do ciclo vigente → applied',
  pg_temp.ev('M', 'confirmed', 'pay_canc_M1', 'essencial', 2990, current_date - 10, current_date + 20) = 'applied');
select pg_temp.check('M: cota do ciclo vigente concedida; assinatura continua active',
  pg_temp.grants('pay_canc_M1') = 1 and (pg_temp.sub('M')).status = 'active');
-- N: vencimento do ciclo iniciado em cancel_at → registrado vencido, sem past_due
select pg_temp.req('N');
select pg_temp.check('N: vencimento do ciclo iniciado em cancel_at → reconcile_payment_after_cancel',
  pg_temp.ev('N', 'overdue', 'pay_canc_N1', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'reconcile_payment_after_cancel');
select pg_temp.check('N: pagamento vencido registrado; assinatura continua active (sem past_due)',
  pg_temp.paystatus('pay_canc_N1') = 'overdue' and (pg_temp.sub('N')).status = 'active'
  and (pg_temp.sub('N')).grace_until is null);

-- ================================================================ M-1: cancelada não ganha cota
select pg_temp.check('K: pagamento confirmado de assinatura canceled → reconcile_canceled_subscription',
  pg_temp.ev('K', 'confirmed', 'pay_canc_K1', 'essencial', 2990, current_date - 1, ((current_date - 1) + interval '1 month')::date, 'sub_canc_K') = 'reconcile_canceled_subscription');
select pg_temp.check('M-1: nenhuma concessão criada para o pagamento da assinatura canceled',
  pg_temp.grants('pay_canc_K1') = 0);
select pg_temp.check('K: assinatura continua canceled',
  (pg_temp.sub('K')).status = 'canceled');

-- ================================================================ ramo 'restored'
-- O1: ciclo vigente, pago — remoção de cobrança paga não muda o fato; restore é fato final.
select pg_temp.check('O1: pagamento do ciclo vigente → applied',
  pg_temp.ev('O', 'confirmed', 'pay_canc_O1', 'essencial', 2990, current_date - 10, current_date + 20) = 'applied');
select pg_temp.check('O1: remoção de cobrança paga → reconcile (o fato permanece pago)',
  pg_temp.ev('O', 'canceled', 'pay_canc_O1', 'essencial', 2990, current_date - 10, current_date + 20) = 'reconcile_paid_payment_canceled'
  and pg_temp.paystatus('pay_canc_O1') = 'paid');
select pg_temp.check('O1: restore de cobrança paga → ignored_stale (fato final)',
  pg_temp.ev('O', 'restored', 'pay_canc_O1', 'essencial', 2990, current_date - 10, current_date + 20) = 'ignored_stale');
-- O2: ciclo seguinte (vencimento futuro), removida antes de pagar → restaurada (pending) → paga; X3c
select pg_temp.check('O2: remoção da cobrança do ciclo seguinte → applied',
  pg_temp.ev('O', 'canceled', 'pay_canc_O2', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'applied');
select pg_temp.check('O2: cobrança removida registrada', pg_temp.paystatus('pay_canc_O2') = 'canceled');
select pg_temp.check('O2: restore → applied',
  pg_temp.ev('O', 'restored', 'pay_canc_O2', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'applied');
select pg_temp.check('O2: cobrança com vencimento futuro restaurada volta a pending (D11)',
  pg_temp.paystatus('pay_canc_O2') = 'pending');
select pg_temp.check('O2: restore repetido em pending → duplicate',
  pg_temp.ev('O', 'restored', 'pay_canc_O2', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'duplicate');
select pg_temp.check('O2: pagamento da cobrança restaurada → applied',
  pg_temp.ev('O', 'confirmed', 'pay_canc_O2', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'applied');
select pg_temp.check('O2: cota concedida após o restore (X3c: o restore não quebra a concessão)',
  pg_temp.grants('pay_canc_O2') = 1);
-- P: restore histórico — cobrança da assinatura anterior, vencida, volta 'overdue'; vigente intocada
select pg_temp.check('P: restore histórico → applied',
  apply_payment_event('asaas', 'restored', 'pay_canc_P_OLD', pg_temp.biz('P'), 'subscription', 'essencial', 2990, null,
                      current_date - 40, current_date - 10, 'sub_canc_P_OLD', now()) = 'applied');
select pg_temp.check('P: cobrança vencida restaurada volta overdue; vigente intocada',
  pg_temp.paystatus('pay_canc_P_OLD') = 'overdue'
  and (pg_temp.sub('P')).provider_subscription_id = 'sub_canc_P_NEW'
  and (pg_temp.sub('P')).status = 'active' and (pg_temp.sub('P')).plan = 'profissional');
-- Restore de pagamento desconhecido da assinatura anterior → conciliação, sem registro
select pg_temp.check('P: restore de pagamento desconhecido da assinatura anterior → reconcile_historical_payment',
  apply_payment_event('asaas', 'restored', 'pay_canc_P_DESCONHECIDO', pg_temp.biz('P'), 'subscription', 'essencial', 2990, null,
                      current_date - 40, current_date - 10, 'sub_canc_P_OLD', now()) = 'reconcile_historical_payment');
select pg_temp.check('P: pagamento desconhecido não é registrado',
  not exists (select 1 from payments where provider_payment_id = 'pay_canc_P_DESCONHECIDO'));
-- Restore de pagamento desconhecido da assinatura vigente → registrado como pendente (D12: o DELETE pode ter se perdido)
select pg_temp.check('O3: restore de pagamento desconhecido da vigente → applied',
  pg_temp.ev('O', 'restored', 'pay_canc_O3', 'essencial', 2990, current_date + 20, ((current_date + 20) + interval '1 month')::date) = 'applied');
select pg_temp.check('O3: pagamento desconhecido registrado como pending', pg_temp.paystatus('pay_canc_O3') = 'pending');

-- ================================================================ M-2 pelo ramo de tolerância
-- J: pedido de troca aberto ainda ativa; depois a tolerância vence com cancelamento pedido —
-- o abandono vale para o cancelamento por tolerância também, não só para o a pedido.
select pg_temp.check('J: troca de plano agendada ainda ativa',
  (select status from request_plan_change(pg_temp.biz('J'), 'profissional', true)) = 'ok');

-- ================================================================ finalização pelo ciclo de vida
-- G: pedido + provedor confirmado + cancel_at alcançado → canceled. H: sem confirmação do provedor → fica.
-- I: cancel_at futuro → fica. J: tolerância vencida + pedido → cancelada pelo ramo de tolerância.
select pg_temp.req('G');
update subscriptions set cancel_provider_confirmed_at = now(), cancel_at = current_date - 1 where business_id = pg_temp.biz('G');
select pg_temp.req('H');
update subscriptions set cancel_at = current_date - 1 where business_id = pg_temp.biz('H');
select pg_temp.req('I');
update subscriptions set cancel_provider_confirmed_at = now() where business_id = pg_temp.biz('I');
select pg_temp.req('J');
update subscriptions set status = 'past_due', grace_until = now() - interval '1 hour',
       cancel_requested_at = now(), cancel_at = current_date - 1, cancel_provider_confirmed_at = now()
 where business_id = pg_temp.biz('J');
-- F já tem pedido (re-pedido acima); simula a efetivação e o alcance da data
update subscriptions set cancel_provider_confirmed_at = now(), cancel_at = current_date - 1 where business_id = pg_temp.biz('F');

create temp table run (trial_expired int, grace_canceled int, billing_rows_ended int, stale_paused int, cancel_finalized int);
grant all on run to service_role;
insert into run select * from run_subscription_lifecycle();
select pg_temp.check('varredura: 0 trials expirados', (select trial_expired from run) = 0);
select pg_temp.check('varredura: 1 cancelada por tolerância (J)', (select grace_canceled from run) = 1);
select pg_temp.check('varredura: 2 cancelamentos a pedido finalizados (F e G)', (select cancel_finalized from run) = 2);
select pg_temp.check('varredura: 0 paused_billing descartadas', (select stale_paused from run) = 0);
select pg_temp.check('G: ativa com pedido + provedor confirmado + data alcançada → canceled, com canceled_at',
  (pg_temp.sub('G')).status = 'canceled' and (pg_temp.sub('G')).canceled_at is not null);
select pg_temp.check('G: linha ativa do histórico encerrada',
  (select status = 'ended' and ended_at is not null from billing_subscriptions where business_id = pg_temp.biz('G')));
select pg_temp.check('G: op finalize/ok registrada',
  (select count(*) from subscription_cancellation_ops where business_id = pg_temp.biz('G') and kind = 'finalize' and outcome = 'ok') = 1);
select pg_temp.check('H: sem confirmação do provedor → continua active (nunca cancelar localmente enquanto o provedor pode cobrar)',
  (pg_temp.sub('H')).status = 'active');
select pg_temp.check('I: cancel_at futuro → continua active',
  (pg_temp.sub('I')).status = 'active');
select pg_temp.check('J: past_due com tolerância vencida → canceled pelo ramo de tolerância',
  (pg_temp.sub('J')).status = 'canceled');
select pg_temp.check('J: linha ativa encerrada',
  (select status = 'ended' from billing_subscriptions where business_id = pg_temp.biz('J')));
select pg_temp.check('M-2: pedido de troca de F abandonado na finalização (não bloqueia nova troca)',
  (select status from subscription_plan_changes where business_id = pg_temp.biz('F')) = 'abandoned');
select pg_temp.check('M-2: pedido de troca de J abandonado também no cancelamento por tolerância',
  (select status from subscription_plan_changes where business_id = pg_temp.biz('J')) = 'abandoned');
select pg_temp.check('M-2: claim do pedido abandonado → nothing',
  (select status from claim_plan_change_sync((select id from subscription_plan_changes where business_id = pg_temp.biz('F')))) = 'nothing');
select pg_temp.check('F: reassinatura aceita após o cancelamento (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('F'), 'essencial')) = 'ok');
select pg_temp.check('F: begin limpa os flags do cancelamento anterior (novo ciclo não herda o bloqueio)',
  (pg_temp.sub('F')).cancel_requested_at is null and (pg_temp.sub('F')).cancel_at is null
  and (pg_temp.sub('F')).cancel_provider_confirmed_at is null);
select pg_temp.check('reversão após a finalização → already_canceled (o caminho é reassinar)',
  revert_subscription_cancellation(pg_temp.biz('G')) = 'already_canceled');

-- Idempotência: segunda varredura não finaliza nada de novo.
select pg_temp.check('segunda varredura é idempotente (tudo 0)',
  (select trial_expired + grace_canceled + billing_rows_ended + stale_paused + cancel_finalized from run_subscription_lifecycle()) = 0);

-- ================================================================ Q: restore de cobrança vencida (caminho vigente)
-- (depois do lifecycle: Q vai para past_due com tolerância vencida e não pode contaminar a varredura)
select pg_temp.check('Q: vencimento do ciclo vigente → applied',
  pg_temp.ev('Q', 'overdue', 'pay_canc_Q1', 'essencial', 2990, current_date - 10, current_date + 20) = 'applied');
select pg_temp.check('Q: pagamento overdue; assinatura past_due com tolerância',
  pg_temp.paystatus('pay_canc_Q1') = 'overdue' and (pg_temp.sub('Q')).status = 'past_due');
select pg_temp.check('Q: remoção da cobrança vencida → applied',
  pg_temp.ev('Q', 'canceled', 'pay_canc_Q1', 'essencial', 2990, current_date - 10, current_date + 20) = 'applied');
select pg_temp.check('Q: cobrança vencida registrada como canceled', pg_temp.paystatus('pay_canc_Q1') = 'canceled');
select pg_temp.check('Q: restore → applied',
  pg_temp.ev('Q', 'restored', 'pay_canc_Q1', 'essencial', 2990, current_date - 10, current_date + 20) = 'applied');
select pg_temp.check('Q: cobrança vencida restaurada volta overdue (D11); assinatura continua past_due',
  pg_temp.paystatus('pay_canc_Q1') = 'overdue' and (pg_temp.sub('Q')).status = 'past_due');
reset role;

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000ca1';
select pg_temp.expect_error('dono não pede cancelamento', $q$select * from request_subscription_cancellation(pg_temp.biz('A'))$q$, '42501');
select pg_temp.expect_error('dono não reverte cancelamento', $q$select revert_subscription_cancellation(pg_temp.biz('A'))$q$, '42501');
select pg_temp.expect_error('dono não lê o histórico de operações', $q$select count(*) from subscription_cancellation_ops$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não pede cancelamento', $q$select * from request_subscription_cancellation(pg_temp.biz('A'))$q$, '42501');
reset role;
