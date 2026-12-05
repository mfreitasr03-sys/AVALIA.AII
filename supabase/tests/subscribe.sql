-- Testes do início da assinatura e da elegibilidade por tipo de crédito (C4a). Rodado por scripts/test-db.sh.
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
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Sub ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.row_of(tag text) returns billing_subscriptions language sql stable as $$
  select * from billing_subscriptions where business_id = pg_temp.biz($1) order by created_at desc limit 1 $$;
create temp table r (tag text, status text, row_id uuid, customer text, subscription text, due date, token uuid);
grant all on r to service_role;
create function pg_temp.begin(tag text, plan plan_t) returns void language sql as $$
  insert into r select $1, b.* from begin_subscription_checkout(pg_temp.biz($1), $2) b $$;
create function pg_temp.tok(tag text) returns uuid language sql stable as $$ select (pg_temp.row_of($1)).checkout_token $$;
create function pg_temp.release(tag text) returns boolean language sql as $$ select release_subscription_checkout((pg_temp.row_of($1)).id, pg_temp.tok($1)) $$;
create function pg_temp.last(tag text) returns r language sql stable as $$ select * from r where r.tag = $1 order by ctid desc limit 1 $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000004a1', '{"business_name":"Sub A"}'),
  ('00000000-0000-0000-0000-0000000004a2', '{"business_name":"Sub B"}'),
  ('00000000-0000-0000-0000-0000000004a3', '{"business_name":"Sub C"}'),
  ('00000000-0000-0000-0000-0000000004a4', '{"business_name":"Sub D"}'),
  ('00000000-0000-0000-0000-0000000004a5', '{"business_name":"Sub E"}');
-- A: trial em andamento, linha criada com o provedor padrão antigo ('stripe') e sem vínculo
update subscriptions set billing_provider = 'stripe', trial_ends_at = now() + interval '3 days' where business_id = pg_temp.biz('A');
-- B: trial vencido (status ainda trialing)
update subscriptions set trial_ends_at = now() - interval '1 day' where business_id = pg_temp.biz('B');
-- C: vínculo com outro provedor
update subscriptions set billing_provider = 'stripe', provider_customer_id = 'cus_stripe_C' where business_id = pg_temp.biz('C');
-- D: assinatura vigente
update subscriptions set status = 'active', plan = 'essencial' where business_id = pg_temp.biz('D');

-- ================================================================ begin_subscription_checkout
set role service_role;
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: ok, linha pending nova, sem ids',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.row_of('A')).status = 'pending'
  and (pg_temp.last('A')).customer is null and (pg_temp.last('A')).subscription is null);
select pg_temp.check('A: referência = id da linha do histórico', (pg_temp.last('A')).row_id = (pg_temp.row_of('A')).id);
select pg_temp.check('A: pending_plan gravado; trial antigo stripe sem vínculo passa a asaas; status intacto',
  (pg_temp.sub('A')).pending_plan = 'essencial' and (pg_temp.sub('A')).billing_provider = 'asaas'
  and (pg_temp.sub('A')).status = 'trialing' and (pg_temp.sub('A')).plan is null);
select pg_temp.check('A: primeira cobrança vence na data (SP) do fim do trial',
  (pg_temp.last('A')).due = ((pg_temp.sub('A')).trial_ends_at at time zone 'America/Sao_Paulo')::date);
select pg_temp.check('A: reserva de execução tomada (token e prazo)',
  (pg_temp.last('A')).token is not null and (pg_temp.last('A')).token = pg_temp.tok('A')
  and (pg_temp.row_of('A')).checkout_locked_until > now());
-- ---------------------------------------------------------------- reserva de execução (corrida)
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: execução concorrente com reserva vigente → in_progress, sem token e sem nova linha',
  (pg_temp.last('A')).status = 'in_progress' and (pg_temp.last('A')).token is null
  and (select count(*) from billing_subscriptions where business_id = pg_temp.biz('A')) = 1);
select pg_temp.check('release com token errado → false', not release_subscription_checkout((pg_temp.row_of('A')).id, gen_random_uuid()));
select pg_temp.check('release com o token vigente → true', pg_temp.release('A'));
select pg_temp.check('release limpa a reserva', pg_temp.tok('A') is null and (pg_temp.row_of('A')).checkout_locked_until is null);
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: nova tentativa reaproveita a MESMA linha pending',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.last('A')).row_id = (select row_id from r where tag = 'A' order by ctid limit 1)
  and (select count(*) from billing_subscriptions where business_id = pg_temp.biz('A')) = 1);
select pg_temp.begin('A', 'profissional');
select pg_temp.check('A: checkout em aberto com outro plano → plan_mismatch, nada muda',
  (pg_temp.last('A')).status = 'plan_mismatch' and (pg_temp.sub('A')).pending_plan = 'essencial');
-- Prazo vencido: outra execução assume com token novo; a anterior perde o direito de gravar (fencing)
create temp table old_tok as select pg_temp.tok('A') as t;
grant all on old_tok to service_role;
reset role;
update billing_subscriptions set checkout_locked_until = now() - interval '1 second' where id = (pg_temp.row_of('A')).id;
set role service_role;
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: reserva vencida é assumida com token novo',
  (pg_temp.last('A')).status = 'ok' and pg_temp.tok('A') <> (select t from old_tok));
select link_billing_subscription((pg_temp.row_of('A')).id, (select t from old_tok), 'cus_A') as res \gset l0_
select pg_temp.check('A: vínculo com token antigo → lost, nada gravado', :'l0_res' = 'lost' and (pg_temp.row_of('A')).provider_customer_id is null);
select pg_temp.check('release com token antigo → false, reserva nova intacta',
  not release_subscription_checkout((pg_temp.row_of('A')).id, (select t from old_tok)) and pg_temp.tok('A') is not null);
select pg_temp.expect_error('vínculo sem token', $q$select link_billing_subscription((pg_temp.row_of('A')).id, null, 'cus_A')$q$, '22023');
select pg_temp.expect_error('prazo da reserva inválido', $q$select * from begin_subscription_checkout(pg_temp.biz('B'), 'essencial', 'asaas', 5)$q$, '22023');

select pg_temp.begin('B', 'profissional');
select pg_temp.check('B: trial vencido → vence hoje (SP)',
  (pg_temp.last('B')).status = 'ok' and (pg_temp.last('B')).due = (now() at time zone 'America/Sao_Paulo')::date);
select pg_temp.begin('C', 'essencial');
select pg_temp.check('C: vínculo com outro provedor → provider_conflict, sem linha e sem alterar',
  (pg_temp.last('C')).status = 'provider_conflict' and pg_temp.row_of('C') is null
  and (pg_temp.sub('C')).billing_provider = 'stripe' and (pg_temp.sub('C')).pending_plan is null);
select pg_temp.begin('D', 'profissional');
select pg_temp.check('D: assinatura vigente → already_subscribed, sem linha', (pg_temp.last('D')).status = 'already_subscribed' and pg_temp.row_of('D') is null);
select pg_temp.check('negócio inexistente → unknown_business',
  (select status from begin_subscription_checkout('00000000-0000-0000-0000-000000000bad', 'essencial')) = 'unknown_business');
select pg_temp.expect_error('plano fora de venda', $q$select * from begin_subscription_checkout(pg_temp.biz('B'), 'monthly')$q$, '22023');

-- ================================================================ link_billing_subscription
-- (chamada e conferência em comandos separados: um comando não vê o efeito da própria chamada)
select link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), 'cus_A') as res \gset l1_
select pg_temp.check('A: vínculo do cliente → linked; linha continua pending',
  :'l1_res' = 'linked' and (pg_temp.row_of('A')).status = 'pending' and (pg_temp.row_of('A')).provider_customer_id = 'cus_A');
select pg_temp.check('A: cliente gravado em subscriptions antes da assinatura', (pg_temp.sub('A')).provider_customer_id = 'cus_A');
select pg_temp.check('A: mesmo vínculo de novo → linked (idempotente)', link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), 'cus_A') = 'linked');
select link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), 'cus_OUTRO') as res \gset l2_
select pg_temp.check('A: outro cliente → conflict, nada alterado', :'l2_res' = 'conflict' and (pg_temp.sub('A')).provider_customer_id = 'cus_A');
select link_billing_subscription((pg_temp.row_of('B')).id, pg_temp.tok('B'), 'cus_A') as res \gset l3_
select pg_temp.check('B: cliente de outro negócio → conflict', :'l3_res' = 'conflict' and (pg_temp.row_of('B')).provider_customer_id is null);
select link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), 'cus_A', 'sub_A1') as res \gset l4_
select pg_temp.check('A: vínculo da assinatura → linha active, linked_at, subscriptions aponta para ela',
  :'l4_res' = 'linked' and (pg_temp.row_of('A')).status = 'active' and (pg_temp.row_of('A')).linked_at is not null
  and (pg_temp.sub('A')).provider_subscription_id = 'sub_A1');
select pg_temp.check('A: vínculo não muda status nem plano da assinatura (quem ativa é o pagamento)',
  (pg_temp.sub('A')).status = 'trialing' and (pg_temp.sub('A')).plan is null);
select link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), 'cus_A', 'sub_A2') as res \gset l5_
select pg_temp.check('A: outra assinatura para a mesma linha → conflict', :'l5_res' = 'conflict' and (pg_temp.sub('A')).provider_subscription_id = 'sub_A1');
select pg_temp.release('A');
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: checkout retomado após o vínculo devolve os ids gravados (não cria de novo)',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.last('A')).customer = 'cus_A' and (pg_temp.last('A')).subscription = 'sub_A1');
select pg_temp.check('linha inexistente → not_open', link_billing_subscription(gen_random_uuid(), gen_random_uuid(), 'cus_X') = 'not_open');
select pg_temp.expect_error('cliente vazio', $q$select link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), ' ')$q$, '22023');
reset role;

-- ---------------------------------------------------------------- histórico preservado
select pg_temp.expect_error('id do provedor não é sobrescrito',
  $q$update billing_subscriptions set provider_subscription_id = 'sub_TROCA' where id = (pg_temp.row_of('A')).id$q$, '23514');
select pg_temp.expect_error('plano da linha não muda', $q$update billing_subscriptions set plan = 'profissional' where id = (pg_temp.row_of('A')).id$q$, '23514');
select pg_temp.expect_error('segunda linha em aberto no mesmo negócio',
  $q$insert into billing_subscriptions (business_id, provider, plan) values (pg_temp.biz('A'), 'asaas', 'essencial')$q$, '23505');
-- Encerrada (C4d fará isso): a linha fica no histórico e outra pode abrir
update billing_subscriptions set status = 'ended', ended_at = now() where id = (pg_temp.row_of('A')).id;
select pg_temp.check('encerrada mantém os ids', (select provider_subscription_id from billing_subscriptions where business_id = pg_temp.biz('A') and status = 'ended') = 'sub_A1');
select pg_temp.check('linha encerrada não aceita vínculo', link_billing_subscription((pg_temp.row_of('A')).id, pg_temp.tok('A'), 'cus_A', 'sub_A1') = 'not_open');
set role service_role;
select pg_temp.expect_error('service_role não apaga histórico', $q$delete from billing_subscriptions$q$, '42501');
reset role;

-- previous_open: assinatura encerrada no status, mas linha ainda em aberto (reassinatura é da C4d)
select link_billing_subscription((pg_temp.row_of('B')).id, pg_temp.tok('B'), 'cus_B', 'sub_B1');
update subscriptions set status = 'canceled' where business_id = pg_temp.biz('B');
set role service_role;
select pg_temp.begin('B', 'profissional');
select pg_temp.check('B: canceled com linha em aberto → previous_open', (pg_temp.last('B')).status = 'previous_open');
reset role;

-- ---------------------------------------------------------------- marcador de criação (C)
-- C tinha vínculo de outro provedor; libera para usar como negócio limpo
update subscriptions set billing_provider = 'asaas', provider_customer_id = null where business_id = pg_temp.biz('C');
set role service_role;
select pg_temp.begin('C', 'essencial');
select mark_checkout_creation((pg_temp.row_of('C')).id, pg_temp.tok('C'), 'customer') as res \gset m1_
select pg_temp.check('marca a criação do cliente', :'m1_res' = 'marked' and (pg_temp.row_of('C')).customer_create_started_at is not null);
select pg_temp.check('segunda marcação → already_marked (não criar)',
  mark_checkout_creation((pg_temp.row_of('C')).id, pg_temp.tok('C'), 'customer') = 'already_marked');
select pg_temp.check('marcação com token errado → lost', mark_checkout_creation((pg_temp.row_of('C')).id, gen_random_uuid(), 'subscription') = 'lost');
select pg_temp.check('conciliação manual com reserva vigente → locked', clear_checkout_creation((pg_temp.row_of('C')).id, 'customer') = 'locked');
select pg_temp.check('limpeza com token errado → lost', clear_checkout_creation((pg_temp.row_of('C')).id, 'customer', gen_random_uuid()) = 'lost');
select clear_checkout_creation((pg_temp.row_of('C')).id, 'customer', pg_temp.tok('C')) as res \gset c1_
select pg_temp.check('limpeza com token (recusa definitiva) → cleared', :'c1_res' = 'cleared' and (pg_temp.row_of('C')).customer_create_started_at is null);
select pg_temp.check('limpeza sem marcador → not_marked', clear_checkout_creation((pg_temp.row_of('C')).id, 'customer', pg_temp.tok('C')) = 'not_marked');
select mark_checkout_creation((pg_temp.row_of('C')).id, pg_temp.tok('C'), 'customer');
select link_billing_subscription((pg_temp.row_of('C')).id, pg_temp.tok('C'), 'cus_C') as res \gset c2_
select pg_temp.check('vínculo do cliente limpa o marcador do cliente', :'c2_res' = 'linked' and (pg_temp.row_of('C')).customer_create_started_at is null);
select pg_temp.check('cliente já vinculado → already_linked', mark_checkout_creation((pg_temp.row_of('C')).id, pg_temp.tok('C'), 'customer') = 'already_linked');
select mark_checkout_creation((pg_temp.row_of('C')).id, pg_temp.tok('C'), 'subscription');
select pg_temp.release('C');
select pg_temp.check('conciliação manual sem confirmação → not_confirmed',
  clear_checkout_creation((pg_temp.row_of('C')).id, 'subscription') = 'not_confirmed');
select pg_temp.check('conciliação manual com marcador recente → too_recent (chamada antiga pode estar em curso)',
  clear_checkout_creation((pg_temp.row_of('C')).id, 'subscription', null, true) = 'too_recent');
update billing_subscriptions set subscription_create_started_at = now() - interval '61 minutes',
       checkout_token = gen_random_uuid() -- token de uma execução antiga (reserva vencida)
 where id = (pg_temp.row_of('C')).id;
create temp table stale_tok as select pg_temp.tok('C') as t;
grant all on stale_tok to service_role;
select clear_checkout_creation((pg_temp.row_of('C')).id, 'subscription', null, true) as res \gset c3_
select pg_temp.check('conciliação manual confirmada, marcador antigo, sem reserva → cleared',
  :'c3_res' = 'cleared' and (pg_temp.row_of('C')).subscription_create_started_at is null);
select pg_temp.check('conciliação manual invalida o token da execução antiga',
  pg_temp.tok('C') is null
  and link_billing_subscription((pg_temp.row_of('C')).id, (select t from stale_tok), 'cus_C', 'sub_C_antiga') = 'lost');
select pg_temp.expect_error('passo inválido', $q$select mark_checkout_creation((pg_temp.row_of('C')).id, gen_random_uuid(), 'pack')$q$, '22023');
reset role;

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000004a1';
select pg_temp.expect_error('dono inicia checkout direto', $q$select * from begin_subscription_checkout(pg_temp.biz('A'), 'essencial')$q$, '42501');
select pg_temp.expect_error('dono marca criação', $q$select mark_checkout_creation(gen_random_uuid(), gen_random_uuid(), 'customer')$q$, '42501');
select pg_temp.expect_error('dono limpa marcador', $q$select clear_checkout_creation(gen_random_uuid(), 'customer')$q$, '42501');
select pg_temp.expect_error('dono libera reserva', $q$select release_subscription_checkout(gen_random_uuid(), gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono grava vínculo', $q$select link_billing_subscription(gen_random_uuid(), gen_random_uuid(), 'cus')$q$, '42501');
select pg_temp.expect_error('dono lê histórico', $q$select * from billing_subscriptions$q$, '42501');
select pg_temp.expect_error('dono consulta elegibilidade', $q$select subscription_plan_eligible(s) from subscriptions s$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon inicia checkout', $q$select * from begin_subscription_checkout(gen_random_uuid(), 'essencial')$q$, '42501');
select pg_temp.expect_error('anon lê histórico', $q$select * from billing_subscriptions$q$, '42501');
reset role;

-- ================================================================ elegibilidade por tipo
-- E: trial em andamento com 10 créditos de trial; mensagens para reservar.
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
values (pg_temp.biz('E'), 'Cliente E', '+5521900004555', now(), 'manual');
create temp table msgs (n int, id uuid);
grant all on msgs to service_role;
do $$
declare i int; ap uuid; mid uuid; c uuid := (select id from customers where business_id = pg_temp.biz('E'));
begin
  for i in 1..8 loop
    insert into appointments (business_id, customer_id, served_at) values (pg_temp.biz('E'), c, now()) returning id into ap;
    insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
      values (pg_temp.biz('E'), ap, c, now(), 'SE' || lpad(i::text, 6, '0')) returning id into mid;
    insert into msgs values (i, mid);
  end loop;
end $$;
create function pg_temp.msg(n int) returns uuid language sql stable as $$ select id from msgs where msgs.n = $1 $$;
create function pg_temp.source_of(n int) returns credit_source_t language sql stable as $$
  select g.source from credit_ledger l join credit_grants g on g.id = l.grant_id
   where l.message_id = pg_temp.msg($1) and l.entry_type = 'consume' $$;
insert into payments (id, business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, period_start, period_end, paid_at)
values ('00000000-0000-4000-8000-0000000e0001', pg_temp.biz('E'), 'asaas', 'pay_E1', 'subscription', 'essencial', null, 2990, 'paid', now() + interval '1 day', now() + interval '1 month', now()),
       ('00000000-0000-4000-8000-0000000e0002', pg_temp.biz('E'), 'asaas', 'pay_E2', 'pack', 'essencial', 5, 800, 'paid', null, null, now());

set role service_role;
select reserve_credit(pg_temp.msg(1)) as res \gset r1_
select pg_temp.check('trial: reserva do trial', :'r1_res' = 'reserved' and pg_temp.source_of(1) = 'trial');
reset role;
-- Pagamento antecipado: franquia começa no fim do trial (futuro) → trial continua valendo até lá
update subscriptions set status = 'active', plan = 'essencial' where business_id = pg_temp.biz('E');
insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
values (pg_temp.biz('E'), 'plan_cycle', 'essencial', '00000000-0000-4000-8000-0000000e0001', 20, now() + interval '1 day', now() + interval '1 day', now() + interval '1 month');
set role service_role;
select pg_temp.check('pago antes do fim do trial: trial ainda vale; franquia futura não conta (saldo)', available_credits(pg_temp.biz('E')) = 9);
select reserve_credit(pg_temp.msg(2)) as res \gset r2_
select pg_temp.check('pago antes do fim do trial: trial ainda vale; franquia futura não conta', :'r2_res' = 'reserved' and pg_temp.source_of(2) = 'trial');
reset role;
-- Franquia começou: trial deixa de valer (não acumula), mesmo antes de trial_ends_at
update credit_grants set valid_from = now() - interval '1 minute', period_start = now() - interval '1 minute'
 where business_id = pg_temp.biz('E') and source = 'plan_cycle';
set role service_role;
select pg_temp.check('franquia começou: só os 20 da franquia (trial restante não acumula)', available_credits(pg_temp.biz('E')) = 20);
select reserve_credit(pg_temp.msg(3)) as res \gset r3_
select pg_temp.check('franquia começou: reserva da franquia', :'r3_res' = 'reserved' and pg_temp.source_of(3) = 'plan_cycle');
reset role;
-- Pacote: consumido depois da franquia; vale com a assinatura encerrada
insert into credit_grants (business_id, source, plan, payment_id, quantity, valid_from, expires_at)
values (pg_temp.biz('E'), 'pack', 'essencial', '00000000-0000-4000-8000-0000000e0002', 5, now(), now() + interval '30 days');
set role service_role;
select pg_temp.check('active: franquia antes do pacote (saldo)', available_credits(pg_temp.biz('E')) = 24);
select reserve_credit(pg_temp.msg(4)) as res \gset r4_
select pg_temp.check('active: franquia antes do pacote',
  :'r4_res' = 'reserved' and pg_temp.source_of(4) = 'plan_cycle');
reset role;
update subscriptions set status = 'past_due', grace_until = now() + interval '2 days' where business_id = pg_temp.biz('E');
set role service_role;
select reserve_credit(pg_temp.msg(5)) as res \gset r5_
select pg_temp.check('past_due na tolerância: franquia vale', :'r5_res' = 'reserved' and pg_temp.source_of(5) = 'plan_cycle');
reset role;
update subscriptions set grace_until = now() - interval '1 minute' where business_id = pg_temp.biz('E');
set role service_role;
select pg_temp.check('past_due fora da tolerância: franquia bloqueada, pacote vale (saldo)', available_credits(pg_temp.biz('E')) = 5);
select reserve_credit(pg_temp.msg(6)) as res \gset r6_
select pg_temp.check('past_due fora da tolerância: franquia bloqueada, pacote vale', :'r6_res' = 'reserved' and pg_temp.source_of(6) = 'pack');
reset role;
update subscriptions set status = 'canceled' where business_id = pg_temp.biz('E');
set role service_role;
select pg_temp.check('canceled: pacote continua valendo (saldo)', available_credits(pg_temp.biz('E')) = 4);
select reserve_credit(pg_temp.msg(7)) as res \gset r7_
select pg_temp.check('canceled: pacote continua valendo',
  :'r7_res' = 'reserved' and pg_temp.source_of(7) = 'pack');
reset role;
update subscriptions set status = 'expired' where business_id = pg_temp.biz('E');
update credit_grants set expires_at = now() - interval '1 second', valid_from = now() - interval '1 day' where business_id = pg_temp.biz('E') and source = 'pack';
set role service_role;
select pg_temp.check('expired sem pacote válido: ineligible e saldo 0 (saldo)', available_credits(pg_temp.biz('E')) = 0);
select reserve_credit(pg_temp.msg(8)) as res \gset r8_
select pg_temp.check('expired sem pacote válido: ineligible e saldo 0', :'r8_res' = 'ineligible');
reset role;
-- Ajuste manual: regra anterior (vale no trial vigente; não vale com a assinatura encerrada)
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
values (pg_temp.biz('E'), 'adjustment', 1, now() - interval '1 minute', now() + interval '30 days');
set role service_role;
select pg_temp.check('ajuste: não vale com a assinatura expired', available_credits(pg_temp.biz('E')) = 0);
reset role;
update subscriptions set status = 'trialing', trial_ends_at = now() + interval '1 day' where business_id = pg_temp.biz('E');
set role service_role;
select pg_temp.check('ajuste: vale no trial vigente (franquia não, trial não acumula)', available_credits(pg_temp.biz('E')) = 1);
reset role;
-- Trial vencido (status ainda trialing) e sem crédito: continua ineligible (comportamento anterior)
select pg_temp.check('trial vencido: trial não conta no saldo', available_credits(pg_temp.biz('B')) = 0);
