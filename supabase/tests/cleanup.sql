-- Testes da limpeza LGPD (E2): purga de contas excluídas há mais de 30 dias
-- (purge_deleted_accounts) e expurgo de mensagens skipped_stale antigas
-- (purge_stale_messages). Rodado por scripts/test-db.sh.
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
-- Os ids são capturados numa tabela ANTES de qualquer purga: depois de anonimizada, a linha de
-- 'Purge A' passa a se chamar 'Conta excluída' e a busca por nome não a encontraria mais.
create temp table purge_ids (tag text primary key, business_id uuid);
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select business_id from purge_ids where tag = $1 $$;

-- ---------------------------------------------------------------- normalização do estado herdado
-- A suíte roda TODOS os arquivos no mesmo banco. As duas funções devolvem contagens globais da
-- execução; para as asserções refletirem só os fixtures Purge, o estado herdado que satisfaz os
-- critérios é retirado deles antes (mesmo expediente de lifecycle.sql):
--   (a) contas já elegíveis à purga (deleted_at > 30 dias, sem purged_at) → marcadas purgadas;
--   (b) mensagens skipped_stale com created_at > 90 dias → apagadas.
update businesses set purged_at = now()
 where deleted_at < now() - interval '30 days' and purged_at is null;
delete from messages where status = 'skipped_stale' and created_at < now() - interval '90 days';

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000008a1', '{"business_name":"Purge A"}'),
  ('00000000-0000-0000-0000-0000000008a2', '{"business_name":"Purge B"}'),
  ('00000000-0000-0000-0000-0000000008a3', '{"business_name":"Purge C"}'),
  ('00000000-0000-0000-0000-0000000008a4', '{"business_name":"Purge D"}'),
  ('00000000-0000-0000-0000-0000000008a5', '{"business_name":"Purge E"}'),
  ('00000000-0000-0000-0000-0000000008a6', '{"business_name":"Purge S"}');
insert into purge_ids (tag, business_id)
  select substring(name from 7), id from businesses where name like 'Purge _';
grant select on purge_ids to service_role;

-- A: excluída há 40 dias (elegível), com dados pessoais e financeiros completos
update businesses
   set deleted_at = now() - interval '40 days', city = 'São Paulo', state = 'SP',
       phone_e164 = '+5511900008101', owner_whatsapp_e164 = '+5511900008102',
       google_place_id = 'place_purge_a', google_place_name = 'Purge A no Google',
       google_address = 'Rua A, 123', review_url = 'https://example.com/review-a'
 where id = pg_temp.biz('A');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  values (pg_temp.biz('A'), 'Cliente Purge', '+5521900008101', now(), 'manual');
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '10 days' from customers where business_id = pg_temp.biz('A');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status, sent_at)
  select business_id, id, customer_id, now() - interval '10 days', 'PURGEA01', 'sent', now() - interval '10 days'
    from appointments where business_id = pg_temp.biz('A');
insert into click_events (message_id, business_id, clicked_at, user_agent, ip_hash)
  select id, business_id, now() - interval '5 days', 'ua', 'hash' from messages where business_id = pg_temp.biz('A');
insert into templates (business_id, name, body, is_active)
  values (pg_temp.biz('A'), 'Modelo A', 'Olá, avalie: {link_avaliacao}', true);
insert into whatsapp_connections (business_id, instance_id, phone_e164, status)
  values (pg_temp.biz('A'), 'inst-purge-a', '+5511900008103', 'connected');
insert into review_snapshots (business_id, snapshot_date, total_reviews, rating)
  values (pg_temp.biz('A'), current_date, 12, 4.8);
insert into csv_imports (business_id, filename, total_rows)
  values (pg_temp.biz('A'), 'clientes-a.csv', 3);
insert into opt_outs (business_id, phone_e164, source)
  values (pg_temp.biz('A'), '+5521900008101', 'whatsapp_reply');
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, paid_at)
  values (pg_temp.biz('A'), 'asaas', 'pay_purge_a', 'pack', 'essencial', 5, 800, 'paid', now() - interval '35 days');
insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at)
  values (pg_temp.biz('A'), 'pack', 'essencial',
          (select id from payments where provider_payment_id = 'pay_purge_a'), 5, now() + interval '30 days');
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select pg_temp.biz('A'), g.id, 'consume', -1, (select id from messages where business_id = pg_temp.biz('A'))
    from credit_grants g where g.business_id = pg_temp.biz('A') and g.source = 'pack';
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at, ended_at)
  values (pg_temp.biz('A'), 'asaas', 'essencial', 'ended', 'cus_purge_a', 'sub_purge_a', now() - interval '35 days', now() - interval '31 days');

-- B: excluída há 29 dias (ainda não elegível); C: ativa; D/E: marcadas só no teste do teto
-- (se já nascessem elegíveis, entrariam na 1ª execução e quebrariam as contagens de A).
update businesses set deleted_at = now() - interval '29 days' where id = pg_temp.biz('B');
insert into customers (business_id, name, phone_e164, consent_at, consent_source) values
  (pg_temp.biz('B'), 'Cliente B', '+5521900008102', now(), 'manual'),
  (pg_temp.biz('C'), 'Cliente C', '+5521900008103', now(), 'manual'),
  (pg_temp.biz('D'), 'Cliente D', '+5521900008104', now(), 'manual'),
  (pg_temp.biz('E'), 'Cliente E', '+5521900008105', now(), 'manual');

-- S: mensagens descartadas — 1 antiga avulsa, 1 recente, 1 antiga ENVIADA e 101 antigas em lote
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  values (pg_temp.biz('S'), 'Cliente S', '+5521900008106', now(), 'manual');
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '120 days' from customers where business_id = pg_temp.biz('S');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
  select business_id, id, customer_id, now() - interval '120 days', 'STALE001', 'skipped_stale'
    from appointments where business_id = pg_temp.biz('S');
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '120 days' from customers where business_id = pg_temp.biz('S');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status, sent_at)
  select business_id, id, customer_id, now() - interval '120 days', 'STALE003', 'sent', now() - interval '120 days'
    from appointments a where a.business_id = pg_temp.biz('S')
     and not exists (select 1 from messages m where m.appointment_id = a.id);
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '2 days' from customers where business_id = pg_temp.biz('S');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
  select business_id, id, customer_id, now() - interval '2 days', 'STALE002', 'skipped_stale'
    from appointments a where a.business_id = pg_temp.biz('S')
     and not exists (select 1 from messages m where m.appointment_id = a.id);
update messages set created_at = now() - interval '100 days' where token in ('STALE001', 'STALE003');
update messages set created_at = now() - interval '10 days' where token = 'STALE002';
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '120 days' from customers, generate_series(1, 101)
   where business_id = pg_temp.biz('S');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
  select a.business_id, a.id, a.customer_id, now() - interval '120 days',
         'ST' || lpad(row_number() over (order by a.id)::text, 6, '0'), 'skipped_stale'
    from appointments a where a.business_id = pg_temp.biz('S')
     and not exists (select 1 from messages m where m.appointment_id = a.id);
update messages set created_at = now() - interval '100 days'
 where business_id = pg_temp.biz('S') and token ~ '^ST[0-9]{6}$';

-- ---------------------------------------------------------------- purga de contas (service_role)
set role service_role;
create temp table purge1 (accounts_purged int, customers_deleted bigint, appointments_deleted bigint,
  messages_deleted bigint, click_events_deleted bigint, imports_deleted bigint, snapshots_deleted bigint,
  templates_deleted bigint, connections_deleted bigint);
grant all on purge1 to service_role;
insert into purge1 select * from purge_deleted_accounts(10);
select pg_temp.check('purga: só a conta elegível com dados completos (A) entra na 1ª execução', (select accounts_purged from purge1) = 1);
select pg_temp.check('purga: contagens dos dados pessoais de A',
  (select customers_deleted from purge1) = 1 and (select appointments_deleted from purge1) = 1
  and (select messages_deleted from purge1) = 1 and (select click_events_deleted from purge1) = 1
  and (select imports_deleted from purge1) = 1 and (select snapshots_deleted from purge1) = 1
  and (select templates_deleted from purge1) = 1 and (select connections_deleted from purge1) = 1);

select pg_temp.check('A: clientes, atendimentos, mensagens e cliques apagados',
  (select count(*) from customers where business_id = pg_temp.biz('A')) = 0
  and (select count(*) from appointments where business_id = pg_temp.biz('A')) = 0
  and (select count(*) from messages where business_id = pg_temp.biz('A')) = 0
  and (select count(*) from click_events where business_id = pg_temp.biz('A')) = 0);
select pg_temp.check('A: importações, snapshots, templates próprios e conexão apagados',
  (select count(*) from csv_imports where business_id = pg_temp.biz('A')) = 0
  and (select count(*) from review_snapshots where business_id = pg_temp.biz('A')) = 0
  and (select count(*) from templates where business_id = pg_temp.biz('A')) = 0
  and (select count(*) from whatsapp_connections where business_id = pg_temp.biz('A')) = 0);
select pg_temp.check('A: presets globais de template preservados',
  (select count(*) from templates where business_id is null) = 3);
select pg_temp.check('A: opt-out PRESERVADO (o descadastro continua valendo)',
  (select count(*) from opt_outs where business_id = pg_temp.biz('A')) = 1);
select pg_temp.check('A: financeiro PRESERVADO (pagamento, concessões, ledger, assinatura, histórico)',
  (select count(*) from payments where business_id = pg_temp.biz('A')) = 1
  and (select count(*) from credit_grants where business_id = pg_temp.biz('A')) = 2
  and (select count(*) from credit_ledger where business_id = pg_temp.biz('A')) = 3
  and (select count(*) from subscriptions where business_id = pg_temp.biz('A')) = 1
  and (select count(*) from billing_subscriptions where business_id = pg_temp.biz('A')) = 1);
select pg_temp.check('A: consumo do ledger fica sem mensagem (message_id nulo) e o lançamento permanece',
  (select count(*) from credit_ledger where business_id = pg_temp.biz('A') and entry_type = 'consume' and message_id is null) = 1);
select pg_temp.check('A: linha do negócio anonimizada e marcada como purgada (não apagada)',
  (select name = 'Conta excluída' and phone_e164 is null and owner_whatsapp_e164 is null
     and google_place_id is null and google_place_name is null and google_address is null
     and review_url is null and city is null and state is null
     and deleted_at is not null and purged_at is not null
     from businesses where id = pg_temp.biz('A')));
select pg_temp.check('B: excluída há 29 dias ainda NÃO é purgada',
  (select count(*) from customers where business_id = pg_temp.biz('B')) = 1
  and (select purged_at from businesses where id = pg_temp.biz('B')) is null
  and (select name from businesses where id = pg_temp.biz('B')) = 'Purge B');
select pg_temp.check('C: conta ativa intacta',
  (select count(*) from customers where business_id = pg_temp.biz('C')) = 1
  and (select purged_at from businesses where id = pg_temp.biz('C')) is null);

select pg_temp.check('purga: 2ª execução não faz nada (idempotente)',
  (select accounts_purged from purge_deleted_accounts(10)) = 0);

-- Teto por execução: D e E viram elegíveis agora; com teto 1, uma conta por execução
update businesses set deleted_at = now() - interval '31 days' where id in (pg_temp.biz('D'), pg_temp.biz('E'));
select pg_temp.check('teto: execução com teto 1 purga exatamente 1 conta',
  (select accounts_purged from purge_deleted_accounts(1)) = 1);
select pg_temp.check('teto: resta 1 cliente entre D e E',
  (select count(*) from customers where business_id in (pg_temp.biz('D'), pg_temp.biz('E'))) = 1);
create temp table cap2 (accounts_purged int);
grant all on cap2 to service_role;
insert into cap2 select accounts_purged from purge_deleted_accounts(1);
select pg_temp.check('teto: próxima execução purga a conta restante',
  (select accounts_purged from cap2) = 1
  and (select count(*) from customers where business_id in (pg_temp.biz('D'), pg_temp.biz('E'))) = 0);
select pg_temp.check('teto: esgotadas as elegíveis, devolve 0',
  (select accounts_purged from purge_deleted_accounts(1)) = 0);
select pg_temp.expect_error('teto inválido (0)', $q$select * from purge_deleted_accounts(0)$q$, '22023');
select pg_temp.expect_error('teto inválido (1001)', $q$select * from purge_deleted_accounts(1001)$q$, '22023');

-- ---------------------------------------------------------------- expurgo de skipped_stale
select pg_temp.check('stale: teto por execução respeitado (lote 1 × 100 rodadas = 100 de 102)',
  purge_stale_messages(1) = 100);
select pg_temp.check('stale: restam 2 antigas após o teto',
  (select count(*) from messages where business_id = pg_temp.biz('S') and status = 'skipped_stale'
     and created_at < now() - interval '90 days') = 2);
select pg_temp.check('stale: próxima execução apaga as 2 restantes', purge_stale_messages(1) = 2);
select pg_temp.check('stale: nova execução não apaga nada (idempotente)', purge_stale_messages() = 0);
select pg_temp.check('stale: descartada recente (10 dias) preservada',
  (select count(*) from messages where token = 'STALE002' and status = 'skipped_stale') = 1);
select pg_temp.check('stale: mensagem ENVIADA antiga não é tocada (só skipped_stale sai)',
  (select count(*) from messages where token = 'STALE003' and status = 'sent') = 1);
select pg_temp.expect_error('lote inválido (0)', $q$select purge_stale_messages(0)$q$, '22023');
reset role;

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000008a1';
select pg_temp.expect_error('dono não executa a purga de contas', $q$select * from purge_deleted_accounts()$q$, '42501');
select pg_temp.expect_error('dono não executa o expurgo de descartadas', $q$select purge_stale_messages()$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não executa a purga de contas', $q$select * from purge_deleted_accounts()$q$, '42501');
select pg_temp.expect_error('anon não executa o expurgo de descartadas', $q$select purge_stale_messages()$q$, '42501');
reset role;

-- ---------------------------------------------------------------- E2.1: conta excluída não envia (M1)
-- F e H foram excluídas AGORA (dentro da janela de 30 dias até a purga — exatamente o buraco
-- do M1); G está ativa. As asserções são escopadas nos tokens dos fixtures (banco compartilhado).
insert into auth.users values
  ('00000000-0000-0000-0000-0000000008b1', '{"business_name":"Claim F"}'),
  ('00000000-0000-0000-0000-0000000008b2', '{"business_name":"Claim G"}'),
  ('00000000-0000-0000-0000-0000000008b3', '{"business_name":"Claim H"}');
insert into purge_ids (tag, business_id)
  select 'F', id from businesses where name = 'Claim F'
  union all select 'G', id from businesses where name = 'Claim G'
  union all select 'H', id from businesses where name = 'Claim H';
update businesses set deleted_at = now() where id in (pg_temp.biz('F'), pg_temp.biz('H'));
insert into customers (business_id, name, phone_e164, consent_at, consent_source) values
  (pg_temp.biz('F'), 'Cliente F', '+5521900008201', now(), 'manual'),
  (pg_temp.biz('G'), 'Cliente G', '+5521900008202', now(), 'manual'),
  (pg_temp.biz('H'), 'Cliente H', '+5521900008203', now(), 'manual');
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '1 day' from customers
   where business_id in (pg_temp.biz('F'), pg_temp.biz('H'));
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '1 day' from customers
   where business_id = pg_temp.biz('G');
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() - interval '1 day' from customers
   where business_id = pg_temp.biz('G');
-- F: vencida em 'scheduled' (o cron a pegaria). H: 'send_uncertain' (o reenvio confirmado a pegaria).
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
  select business_id, id, customer_id, now() - interval '1 hour', 'CLMDEL01', 'scheduled'
    from appointments where business_id = pg_temp.biz('F');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status, claimed_at)
  select business_id, id, customer_id, now() - interval '1 hour', 'CLMDEL02', 'send_uncertain', now() - interval '1 hour'
    from appointments where business_id = pg_temp.biz('H');
-- G: duas vencidas, uma por atendimento (token é único); a mais antiga (CLMOK001, no primeiro
-- atendimento) é a que o claim em lote reserva (1 por negócio).
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
  select a.business_id, a.id, a.customer_id, now() - interval '2 hours', 'CLMOK001', 'scheduled'
    from appointments a
   where a.id = (select id from appointments where business_id = pg_temp.biz('G') order by id limit 1);
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status)
  select a.business_id, a.id, a.customer_id, now() - interval '1 hour', 'CLMOK002', 'scheduled'
    from appointments a
   where a.id = (select id from appointments where business_id = pg_temp.biz('G') order by id desc limit 1);

set role service_role;
create temp table claim_manual (id uuid);
grant all on claim_manual to service_role;
insert into claim_manual
  select id from claim_message((select id from messages where token = 'CLMDEL01'), pg_temp.biz('F'));
select pg_temp.check('E2.1: claim_message NÃO reserva mensagem de conta excluída',
  (select count(*) from claim_manual) = 0);
select pg_temp.check('E2.1: mensagem de conta excluída continua scheduled (sem claimed_at) após a tentativa',
  (select status = 'scheduled' and claimed_at is null from messages where token = 'CLMDEL01'));
insert into claim_manual
  select id from claim_message((select id from messages where token = 'CLMDEL02'), pg_temp.biz('H'), true);
select pg_temp.check('E2.1: nem com confirmação o reenvio de incerto reserva mensagem de conta excluída',
  (select count(*) from claim_manual) = 0);
select pg_temp.check('E2.1: incerta de conta excluída continua send_uncertain após a tentativa',
  (select status from messages where token = 'CLMDEL02') = 'send_uncertain');

create temp table claim_due (id uuid);
grant all on claim_due to service_role;
insert into claim_due select id from claim_due_messages(50);
select pg_temp.check('E2.1: claim_due_messages NÃO reserva a vencida de conta excluída',
  not exists (select 1 from claim_due c join messages m on m.id = c.id where m.token = 'CLMDEL01'));
select pg_temp.check('E2.1: vencida de conta excluída segue scheduled e sem claimed_at',
  (select status = 'scheduled' and claimed_at is null from messages where token = 'CLMDEL01'));
select pg_temp.check('E2.1: claim_due_messages reserva normalmente a vencida de conta ativa',
  exists (select 1 from claim_due c join messages m on m.id = c.id where m.token = 'CLMOK001')
  and (select status from messages where token = 'CLMOK001') = 'sending');
create temp table claim_manual_ok (id uuid);
grant all on claim_manual_ok to service_role;
insert into claim_manual_ok
  select id from claim_message((select id from messages where token = 'CLMOK002'), pg_temp.biz('G'));
select pg_temp.check('E2.1: claim_message reserva normalmente em conta ativa',
  (select count(*) from claim_manual_ok) = 1
  and (select status from messages where token = 'CLMOK002') = 'sending');
reset role;
