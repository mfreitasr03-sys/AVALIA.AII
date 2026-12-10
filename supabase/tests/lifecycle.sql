-- Testes do ciclo de vida da assinatura (C4d, E1): expiração de trial, fim da tolerância,
-- reassinatura após o cancelamento por tolerância (fim do R3), saldo só de pacotes e
-- paused_billing antiga → skipped_stale. Rodado por scripts/test-db.sh.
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
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Life ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;

-- ---------------------------------------------------------------- normalização do estado herdado
-- scripts/test-db.sh roda TODOS os arquivos de supabase/tests/*.sql no MESMO banco, em ordem, e
-- run_subscription_lifecycle() devolve contagens GLOBAIS da varredura. Os arquivos anteriores
-- (credits, payments, subscribe, plan_changes, ...) já concluíram suas asserções e deixam no banco
-- estado que satisfaz os critérios da varredura — medido em 2026-12-07: 1 trialing com trial vencido
-- ("Cred B"), 1 past_due com grace_until nulo ("Pag S") e 1 linha 'active' aberta de negócio já
-- canceled ("Sub B", com reserva de checkout ainda vigente, que o saneamento só encerraria ao
-- vencer). Sem normalizar, a varredura 1 devolve trial=2/grace=3 em vez dos valores dos fixtures
-- Life (1/2) e a varredura 2 pode herdar o saneamento da linha de "Sub B". Por isso, ANTES de criar
-- os fixtures Life, o estado herdado é movido para fora de cada critério da varredura:
--   (a) trialing com trial vencido          → trial_ends_at no futuro (continua trialing);
--   (b) past_due com tolerância vencida/nula → grace_until no futuro (continua past_due);
--   (c) linhas abertas ('active'/'pending') de negócios já expired/canceled → 'ended'
--       (encerramento direto, sem a regra de reserva/marcador da função: é arranjo de teste
--       sobre histórico cujas asserções já terminaram, não o caminho de produção);
--   (d) messages paused_billing que já satisfazem o critério de stale (mesmos filtros da
--       função: fora is_test e negócios excluídos) → 'skipped_stale', com o mesmo motivo.
-- Os arquivos que rodam depois (uncertain.sql e as corridas do test-db.sh) usam negócios
-- próprios e não dependem de nenhum desses registros.
update subscriptions
   set trial_ends_at = now() + interval '7 days', updated_at = now()
 where status = 'trialing' and trial_ends_at <= now();
update subscriptions
   set grace_until = now() + interval '2 days', updated_at = now()
 where status = 'past_due' and coalesce(grace_until <= now(), true);
update billing_subscriptions bs
   set status = 'ended', ended_at = now(), updated_at = now()
  from subscriptions s
 where s.business_id = bs.business_id
   and s.status in ('expired', 'canceled')
   and bs.status in ('active', 'pending');
update messages m
   set status = 'skipped_stale',
       failed_reason = 'Pedido com mais de 72h de atraso não é enviado.'
  from appointments a, businesses b
 where m.status = 'paused_billing'
   and a.id = m.appointment_id
   and b.id = m.business_id
   and not m.is_test
   and b.deleted_at is null
   and a.served_at + make_interval(mins => b.delay_minutes) < now() - interval '72 hours';

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000007a1', '{"business_name":"Life T1"}'),
  ('00000000-0000-0000-0000-0000000007a2', '{"business_name":"Life T2"}'),
  ('00000000-0000-0000-0000-0000000007a3', '{"business_name":"Life P1"}'),
  ('00000000-0000-0000-0000-0000000007a4', '{"business_name":"Life P2"}'),
  ('00000000-0000-0000-0000-0000000007a5', '{"business_name":"Life P3"}'),
  ('00000000-0000-0000-0000-0000000007a6', '{"business_name":"Life E1"}');
-- T1: trial vencido; T2: trial vigente
update subscriptions set trial_ends_at = now() - interval '1 hour' where business_id = pg_temp.biz('T1');
-- P1: past_due com tolerância vencida e assinatura ativa no histórico; P2: tolerância vigente; P3: sem grace_until
update subscriptions set status = 'past_due', plan = 'essencial', grace_until = now() - interval '1 hour',
       provider_customer_id = 'cus_P1', provider_subscription_id = 'sub_P1'
 where business_id = pg_temp.biz('P1');
update subscriptions set status = 'past_due', plan = 'essencial', grace_until = now() + interval '2 days'
 where business_id = pg_temp.biz('P2');
update subscriptions set status = 'past_due', plan = 'essencial', grace_until = null
 where business_id = pg_temp.biz('P3');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at)
  values (pg_temp.biz('P1'), 'asaas', 'essencial', 'active', 'cus_P1', 'sub_P1', now());
-- E1: já expired, com pacote válido (pagamento + concessão, padrão de credits.sql)
update subscriptions set status = 'expired', trial_ends_at = now() - interval '10 days' where business_id = pg_temp.biz('E1');

-- Mensagens de E1: uma paused_billing antiga (> 72h após atendimento + espera) e uma recente
create temp table fx as
with c as (insert into customers (business_id, name, phone_e164, consent_at, consent_source)
           select id, 'Cliente Life', '+5521900007111', now(), 'manual' from businesses where name = 'Life E1' returning id, business_id),
     a_old as (insert into appointments (business_id, customer_id, served_at) select business_id, id, now() - interval '100 hours' from c returning id, business_id, customer_id),
     m_old as (insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
               select business_id, id, customer_id, now() - interval '90 hours', 'LIFE0001', 'paused_billing' from a_old returning id),
     a_new as (insert into appointments (business_id, customer_id, served_at) select business_id, id, now() - interval '1 hour' from c returning id, business_id, customer_id),
     m_new as (insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
               select business_id, id, customer_id, now(), 'LIFE0002', 'paused_billing' from a_new returning id)
select (select id from m_old) as old_msg, (select id from m_new) as new_msg;
grant select on fx to service_role;

set role service_role;
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, paid_at)
  values (pg_temp.biz('E1'), 'asaas', 'pay_life_pack', 'pack', 'essencial', 5, 800, 'paid', now());
insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at)
  values (pg_temp.biz('E1'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_life_pack'), 5, now() + interval '30 days');

-- ---------------------------------------------------------------- saldo só de pacotes (available_pack_credits)
select pg_temp.check('E1 (expired): saldo de pacote válido aparece em available_pack_credits', available_pack_credits(pg_temp.biz('E1')) = 5);
select pg_temp.check('E1 (expired): available_credits agregado inclui o pacote', available_credits(pg_temp.biz('E1')) = 5);
select pg_temp.check('T2 (trialing): sem pacote, saldo de pacote é 0 (trial não conta como pacote)', available_pack_credits(pg_temp.biz('T2')) = 0);
select pg_temp.check('P2 (past_due na tolerância): sem pacote, saldo de pacote é 0', available_pack_credits(pg_temp.biz('P2')) = 0);

-- ---------------------------------------------------------------- varredura (run_subscription_lifecycle)
create temp table run1 (trial_expired int, grace_canceled int, billing_rows_ended int, stale_paused int, cancel_finalized int);
grant all on run1 to service_role;
insert into run1 select * from run_subscription_lifecycle();
select pg_temp.check('varredura: 1 trial expirado (T1)', (select trial_expired from run1) = 1);
select pg_temp.check('varredura: 2 cancelados por tolerância (P1 e P3)', (select grace_canceled from run1) = 2);
select pg_temp.check('varredura: 1 linha do histórico encerrada (P1)', (select billing_rows_ended from run1) = 1);
select pg_temp.check('varredura: 1 paused_billing antiga descartada', (select stale_paused from run1) = 1);
select pg_temp.check('varredura: 0 cancelamentos a pedido finalizados (nenhum pedido nas fixtures Life)',
  (select cancel_finalized from run1) = 0);

select pg_temp.check('T1: trialing com trial vencido → expired', (pg_temp.sub('T1')).status = 'expired');
select pg_temp.check('T2: trialing vigente não muda', (pg_temp.sub('T2')).status = 'trialing');
select pg_temp.check('P1: past_due além da tolerância → canceled, com canceled_at', (pg_temp.sub('P1')).status = 'canceled' and (pg_temp.sub('P1')).canceled_at is not null);
select pg_temp.check('P2: past_due dentro da tolerância não muda', (pg_temp.sub('P2')).status = 'past_due');
select pg_temp.check('P3: past_due sem grace_until → canceled', (pg_temp.sub('P3')).status = 'canceled');
select pg_temp.check('P1: linha ativa do histórico encerrada (ended + ended_at)',
  (select status = 'ended' and ended_at is not null from billing_subscriptions where business_id = pg_temp.biz('P1')));
select pg_temp.check('mensagem paused_billing antiga → skipped_stale',
  (select status from messages where id = (select old_msg from fx)) = 'skipped_stale');
select pg_temp.check('mensagem paused_billing recente continua paused_billing',
  (select status from messages where id = (select new_msg from fx)) = 'paused_billing');

-- Fim do R3: depois do cancelamento por tolerância, a reassinatura volta a ser aceita.
select pg_temp.check('P1: reassinatura aceita após cancelamento por tolerância (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('P1'), 'essencial')) = 'ok');
select pg_temp.check('P1: nova linha pending aberta para o novo checkout',
  (select count(*) from billing_subscriptions where business_id = pg_temp.biz('P1') and status = 'pending') = 1);

-- Idempotência: segunda varredura não transiciona nada de novo.
select pg_temp.check('segunda varredura é idempotente (tudo 0)',
  (select trial_expired + grace_canceled + billing_rows_ended + stale_paused + cancel_finalized from run_subscription_lifecycle()) = 0);
reset role;

-- ---------------------------------------------------------------- correção pós-auditoria (A1/M1/M2/M3): reassinatura pós-trial, saneamento, reserve_credit por origem, pacote vencido
insert into auth.users values
  ('00000000-0000-0000-0000-0000000007b1', '{"business_name":"Life T3"}'),
  ('00000000-0000-0000-0000-0000000007b2', '{"business_name":"Life T4"}'),
  ('00000000-0000-0000-0000-0000000007b3', '{"business_name":"Life S1"}'),
  ('00000000-0000-0000-0000-0000000007b4', '{"business_name":"Life C1"}'),
  ('00000000-0000-0000-0000-0000000007b5', '{"business_name":"Life X1"}'),
  ('00000000-0000-0000-0000-0000000007b6', '{"business_name":"Life N1"}'),
  ('00000000-0000-0000-0000-0000000007b7', '{"business_name":"Life N2"}');
-- T3: trial vencido com linha 'active' (checkout concluído sem pagamento); T4: idem com linha 'pending' sem reserva
update subscriptions set trial_ends_at = now() - interval '1 hour' where business_id in (pg_temp.biz('T3'), pg_temp.biz('T4'));
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at)
  values (pg_temp.biz('T3'), 'asaas', 'essencial', 'active', 'cus_T3', 'sub_T3', now());
insert into billing_subscriptions (business_id, provider, plan, status)
  values (pg_temp.biz('T4'), 'asaas', 'essencial', 'pending');
-- S1: JÁ expired antes da varredura, com linha 'active' aberta pré-existente (saneamento)
update subscriptions set status = 'expired', trial_ends_at = now() - interval '10 days' where business_id = pg_temp.biz('S1');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at)
  values (pg_temp.biz('S1'), 'asaas', 'essencial', 'active', 'cus_S1', 'sub_S1', now());
-- C1: canceled com pacote; X1: expired com pacote VENCIDO; N1: expired sem pacote; N2: canceled sem pacote
update subscriptions set status = 'canceled', trial_ends_at = now() - interval '10 days', canceled_at = now() where business_id = pg_temp.biz('C1');
update subscriptions set status = 'expired', trial_ends_at = now() - interval '10 days' where business_id in (pg_temp.biz('X1'), pg_temp.biz('N1'));
update subscriptions set status = 'canceled', trial_ends_at = now() - interval '10 days', canceled_at = now() where business_id = pg_temp.biz('N2');

create temp table fx2 (tag text, msg_id uuid);
grant select on fx2 to service_role;
-- Nota de sintaxe: com CTEs que modificam dados, o WITH vem ANTES do INSERT
-- ("insert into fx2 with c as (insert ...)" falha em tempo de execução com
-- 'WITH clause containing a data-modifying statement must be at the top level').
with c as (insert into customers (business_id, name, phone_e164, consent_at, consent_source)
           select id, 'Cliente Life C1', '+5521900007211', now(), 'manual' from businesses where name = 'Life C1' returning id, business_id),
     a as (insert into appointments (business_id, customer_id, served_at) select business_id, id, now() - interval '1 hour' from c returning id, business_id, customer_id),
     m as (insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
           select business_id, id, customer_id, now(), 'LIFE1001', 'scheduled' from a returning id)
insert into fx2 select 'C1', (select id from m);
with c as (insert into customers (business_id, name, phone_e164, consent_at, consent_source)
           select id, 'Cliente Life N1', '+5521900007212', now(), 'manual' from businesses where name = 'Life N1' returning id, business_id),
     a as (insert into appointments (business_id, customer_id, served_at) select business_id, id, now() - interval '1 hour' from c returning id, business_id, customer_id),
     m as (insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
           select business_id, id, customer_id, now(), 'LIFE1002', 'scheduled' from a returning id)
insert into fx2 select 'N1', (select id from m);
with c as (insert into customers (business_id, name, phone_e164, consent_at, consent_source)
           select id, 'Cliente Life N2', '+5521900007213', now(), 'manual' from businesses where name = 'Life N2' returning id, business_id),
     a as (insert into appointments (business_id, customer_id, served_at) select business_id, id, now() - interval '1 hour' from c returning id, business_id, customer_id),
     m as (insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
           select business_id, id, customer_id, now(), 'LIFE1003', 'scheduled' from a returning id)
insert into fx2 select 'N2', (select id from m);

set role service_role;
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, paid_at) values
  (pg_temp.biz('C1'), 'asaas', 'pay_life_c1pack', 'pack', 'essencial', 3, 800, 'paid', now()),
  (pg_temp.biz('X1'), 'asaas', 'pay_life_x1pack', 'pack', 'essencial', 5, 800, 'paid', now() - interval '40 days');
insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at)
  values (pg_temp.biz('C1'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_life_c1pack'), 3, now() + interval '30 days');
insert into credit_grants (business_id, source, plan, payment_id, quantity, valid_from, expires_at)
  values (pg_temp.biz('X1'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_life_x1pack'), 5, now() - interval '40 days', now() - interval '10 days');

-- (d) pacote vencido: saldo de pacote é 0 em expired (a parte do decide permanece nos unitários)
select pg_temp.check('X1 (expired, pacote vencido): available_pack_credits = 0', available_pack_credits(pg_temp.biz('X1')) = 0);
select pg_temp.check('X1 (expired, pacote vencido): available_credits = 0', available_credits(pg_temp.biz('X1')) = 0);
select pg_temp.check('C1 (canceled): saldo de pacote válido = 3', available_pack_credits(pg_temp.biz('C1')) = 3);

-- Varredura 2: expira T3/T4, encerra active (T3), pending (T4) e a linha pré-existente de S1 (saneamento)
create temp table run2 (trial_expired int, grace_canceled int, billing_rows_ended int, stale_paused int, cancel_finalized int);
grant all on run2 to service_role;
insert into run2 select * from run_subscription_lifecycle();
select pg_temp.check('varredura 2: 2 trials expirados (T3 e T4)', (select trial_expired from run2) = 2);
select pg_temp.check('varredura 2: 3 linhas encerradas (T3 active, T4 pending, S1 saneamento)', (select billing_rows_ended from run2) = 3);
select pg_temp.check('varredura 2: 0 cancelamentos a pedido finalizados', (select cancel_finalized from run2) = 0);
select pg_temp.check('T3: trialing com trial vencido → expired', (pg_temp.sub('T3')).status = 'expired');
select pg_temp.check('T3: linha active encerrada na expiração do trial',
  (select status = 'ended' and ended_at is not null from billing_subscriptions where business_id = pg_temp.biz('T3') and provider_subscription_id = 'sub_T3'));
select pg_temp.check('T4: linha pending (sem reserva vigente) encerrada na expiração do trial',
  (select count(*) from billing_subscriptions where business_id = pg_temp.biz('T4') and status = 'ended') = 1);
select pg_temp.check('S1: saneamento encerra linha aberta de negócio já expired',
  (select status = 'ended' and ended_at is not null from billing_subscriptions where business_id = pg_temp.biz('S1')));
-- (a)/(b)/(e) reassinatura destravada nos três casos
select pg_temp.check('T3: reassinatura aceita após expiração de trial com linha active (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('T3'), 'essencial')) = 'ok');
select pg_temp.check('T4: reassinatura aceita após expiração de trial com linha pending (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('T4'), 'essencial')) = 'ok');
select pg_temp.check('S1: reassinatura aceita após saneamento (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('S1'), 'essencial')) = 'ok');

-- (c) reserve_credit em expired e em canceled consome SOMENTE o pacote; sem pacote, nada consome
select pg_temp.check('E1 (expired): reserve_credit reserva', reserve_credit((select new_msg from fx)) = 'reserved');
select pg_temp.check('E1 (expired): consumo foi do pacote',
  (select g.source from credit_ledger l join credit_grants g on g.id = l.grant_id where l.message_id = (select new_msg from fx) and l.entry_type = 'consume') = 'pack');
select pg_temp.check('E1 (expired): pacote 5 → 4 e trial intocado (10)',
  available_pack_credits(pg_temp.biz('E1')) = 4
  and (select remaining from credit_grants where business_id = pg_temp.biz('E1') and source = 'trial') = 10);
select pg_temp.check('C1 (canceled): reserve_credit reserva', reserve_credit((select msg_id from fx2 where tag = 'C1')) = 'reserved');
select pg_temp.check('C1 (canceled): consumo foi do pacote',
  (select g.source from credit_ledger l join credit_grants g on g.id = l.grant_id where l.message_id = (select msg_id from fx2 where tag = 'C1') and l.entry_type = 'consume') = 'pack');
select pg_temp.check('C1 (canceled): pacote 3 → 2 e trial intocado (10)',
  available_pack_credits(pg_temp.biz('C1')) = 2
  and (select remaining from credit_grants where business_id = pg_temp.biz('C1') and source = 'trial') = 10);
select pg_temp.check('N1 (expired, sem pacote): reserve_credit = ineligible e nada consome',
  reserve_credit((select msg_id from fx2 where tag = 'N1')) = 'ineligible'
  and not exists (select 1 from credit_ledger where message_id = (select msg_id from fx2 where tag = 'N1') and entry_type = 'consume'));
select pg_temp.check('N2 (canceled, sem pacote): reserve_credit = ineligible e nada consome',
  reserve_credit((select msg_id from fx2 where tag = 'N2')) = 'ineligible'
  and not exists (select 1 from credit_ledger where message_id = (select msg_id from fx2 where tag = 'N2') and entry_type = 'consume'));
reset role;


-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000007a1';
select pg_temp.expect_error('dono não executa a varredura', $q$select * from run_subscription_lifecycle()$q$, '42501');
select pg_temp.expect_error('dono não consulta saldo de pacotes', $q$select available_pack_credits(pg_temp.biz('T1'))$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não executa a varredura', $q$select * from run_subscription_lifecycle()$q$, '42501');
reset role;
