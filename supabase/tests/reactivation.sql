-- Testes da reativação do vínculo no histórico após pagamento tardio (E5.1, A-1 do scan
-- de auditoria completa de 2026-12-08). Rodado por scripts/test-db.sh, depois de late_events.sql.
-- Chamada e conferência em comandos separados (um comando não vê o efeito da própria chamada).
-- As asserções são por fixture (nunca contagens globais da varredura: o test-db.sh roda todos
-- os arquivos no mesmo banco e run_subscription_lifecycle() devolve contagens globais).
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
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Reativ ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
-- Estado da assinatura vigente em uma linha comparável (prova de "vigente intocada")
create function pg_temp.substate(tag text) returns text language sql stable as $$
  select status::text || '|' || plan::text || '|' || coalesce(provider_subscription_id, '-')
         || '|' || coalesce(current_period_start::text, '-') || '|' || coalesce(grace_until::text, '-')
    from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.bs(tag text, subid text) returns billing_subscriptions language sql stable as $$
  select * from billing_subscriptions where business_id = pg_temp.biz($1) and provider_subscription_id = $2 $$;
create temp table r (status text, change_id uuid);
grant all on r to service_role;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000009a1', '{"business_name":"Reativ A"}'),
  ('00000000-0000-0000-0000-0000000009a2', '{"business_name":"Reativ B"}'),
  ('00000000-0000-0000-0000-0000000009a3', '{"business_name":"Reativ C"}'),
  ('00000000-0000-0000-0000-0000000009a4', '{"business_name":"Reativ D"}'),
  ('00000000-0000-0000-0000-0000000009a5', '{"business_name":"Reativ E"}');
-- A/B/C: trial vencido com checkout vinculado (linha active no histórico); E: past_due com tolerância vencida
update subscriptions set trial_ends_at = now() - interval '1 hour', plan = 'essencial',
       billing_provider = 'asaas', provider_customer_id = 'cus_R1A', provider_subscription_id = 'sub_R1A'
 where business_id = pg_temp.biz('A');
update subscriptions set trial_ends_at = now() - interval '1 hour', plan = 'essencial'
 where business_id = pg_temp.biz('B');
update subscriptions set trial_ends_at = now() - interval '1 hour', plan = 'essencial',
       billing_provider = 'asaas', provider_customer_id = 'cus_R1C', provider_subscription_id = 'sub_R1C'
 where business_id = pg_temp.biz('C');
update subscriptions set status = 'past_due', plan = 'essencial', grace_until = now() - interval '1 hour',
       billing_provider = 'asaas', provider_customer_id = 'cus_R1E', provider_subscription_id = 'sub_R1E'
 where business_id = pg_temp.biz('E');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at)
values (pg_temp.biz('A'), 'asaas', 'essencial', 'active', 'cus_R1A', 'sub_R1A', now()),
       (pg_temp.biz('C'), 'asaas', 'essencial', 'active', 'cus_R1C', 'sub_R1C', now()),
       (pg_temp.biz('E'), 'asaas', 'essencial', 'active', 'cus_R1E', 'sub_R1E', now());
-- D: ativa profissional vigente (sub_R1D_NEW) + anterior encerrada (sub_R1D_OLD) com pagamento pendente
update subscriptions set status = 'active', plan = 'profissional', billing_provider = 'asaas',
       provider_customer_id = 'cus_R1D', provider_subscription_id = 'sub_R1D_NEW',
       current_period_start = (date '2027-03-10')::timestamp at time zone 'America/Sao_Paulo',
       current_period_end = (date '2027-04-10')::timestamp at time zone 'America/Sao_Paulo'
 where business_id = pg_temp.biz('D');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at, ended_at)
values (pg_temp.biz('D'), 'asaas', 'essencial', 'ended', 'cus_R1D', 'sub_R1D_OLD', (date '2026-11-10')::timestamp at time zone 'America/Sao_Paulo', (date '2027-03-01')::timestamp at time zone 'America/Sao_Paulo'),
       (pg_temp.biz('D'), 'asaas', 'profissional', 'active', 'cus_R1D', 'sub_R1D_NEW', (date '2027-03-01')::timestamp at time zone 'America/Sao_Paulo', null);
insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, period_start, period_end)
values (pg_temp.biz('D'), 'asaas', 'pay_R1D_OLD', 'subscription', 'essencial', 2990, 'pending',
        (date '2027-02-10')::timestamp at time zone 'America/Sao_Paulo',
        (date '2027-03-10')::timestamp at time zone 'America/Sao_Paulo');
create temp table dstate (v text);
insert into dstate select pg_temp.substate('D');

-- ---------------------------------------------------------------- varredura (uma chamada para A, B, C e E)
select * from run_subscription_lifecycle();
select pg_temp.check('A: trial vencido → expired', (pg_temp.sub('A')).status = 'expired');
select pg_temp.check('A: linha active encerrada na expiração do trial',
  (pg_temp.bs('A', 'sub_R1A')).status = 'ended' and (pg_temp.bs('A', 'sub_R1A')).ended_at is not null);
select pg_temp.check('B: trial vencido → expired (sem linha no histórico)',
  (pg_temp.sub('B')).status = 'expired');
select pg_temp.check('C: trial vencido → expired, linha encerrada',
  (pg_temp.bs('C', 'sub_R1C')).status = 'ended');
select pg_temp.check('E: past_due além da tolerância → canceled, com canceled_at',
  (pg_temp.sub('E')).status = 'canceled' and (pg_temp.sub('E')).canceled_at is not null);
select pg_temp.check('E: linha active encerrada no cancelamento por tolerância',
  (pg_temp.bs('E', 'sub_R1E')).status = 'ended');
select pg_temp.check('D: ativa não muda na varredura', pg_temp.substate('D') = (select v from dstate));

-- ---------------------------------------------------------------- R1 — A-1: pagamento tardio da C1 reativa assinatura E vínculo
create temp table r1 (v text);
grant all on r1 to service_role;
insert into r1 select apply_payment_event('asaas', 'confirmed', 'pay_R1A_C1', pg_temp.biz('A'), 'subscription',
  'essencial', 2990, null, (current_date - 1), (current_date + interval '1 month')::date, 'sub_R1A', now());
select pg_temp.check('R1: pagamento tardio da C1 é aplicado', (select v from r1) = 'applied');
select pg_temp.check('R1: assinatura volta para active com o plano e o ciclo da C1',
  (pg_temp.sub('A')).status = 'active' and (pg_temp.sub('A')).plan = 'essencial'
  and (pg_temp.sub('A')).provider_subscription_id = 'sub_R1A');
select pg_temp.check('R1: cota do ciclo da C1 concedida (20 créditos)',
  (select quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_R1A_C1') = 20);
select pg_temp.check('R1: linha do histórico reativada (active, sem ended_at)',
  (pg_temp.bs('A', 'sub_R1A')).status = 'active' and (pg_temp.bs('A', 'sub_R1A')).ended_at is null);
select pg_temp.check('R1: só uma linha aberta do negócio (invariante do índice parcial)',
  (select count(*) from billing_subscriptions where business_id = pg_temp.biz('A') and status <> 'ended') = 1);
truncate r; insert into r select * from request_plan_change(pg_temp.biz('A'), 'profissional', true);
select pg_temp.check('R1: troca de plano aceita após a reativação (request = ok)',
  (select status from r) = 'ok');
select pg_temp.check('R1: pedido de troca referencia a linha reativada',
  (select billing_subscription_id from subscription_plan_changes where id = (select change_id from r))
  = (pg_temp.bs('A', 'sub_R1A')).id);
select pg_temp.check('R1: begin continua already_subscribed para assinatura ativa (correto)',
  (select status from begin_subscription_checkout(pg_temp.biz('A'), 'essencial')) = 'already_subscribed');

-- ---------------------------------------------------------------- R2 — regressão E1/A1: sem pagamento, a reassinatura segue destravada
select pg_temp.check('R2: reassinatura aceita após expiração de trial sem pagamento (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('B'), 'essencial')) = 'ok');
select pg_temp.check('R2: nova linha pending aberta para o novo checkout',
  (select count(*) from billing_subscriptions where business_id = pg_temp.biz('B') and status = 'pending') = 1);

-- ---------------------------------------------------------------- R3 — corrida: novo checkout em voo impede a reativação da linha antiga (sem erro)
select pg_temp.check('R3: begin abre novo checkout enquanto expired (ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('C'), 'essencial')) = 'ok');
create temp table r3 (v text);
grant all on r3 to service_role;
insert into r3 select apply_payment_event('asaas', 'confirmed', 'pay_R1C_C1', pg_temp.biz('C'), 'subscription',
  'essencial', 2990, null, (current_date - 1), (current_date + interval '1 month')::date, 'sub_R1C', now());
select pg_temp.check('R3: pagamento tardio com checkout em voo é aplicado (sem violar o índice único)',
  (select v from r3) = 'applied');
select pg_temp.check('R3: assinatura reativada mesmo com checkout em voo',
  (pg_temp.sub('C')).status = 'active');
select pg_temp.check('R3: linha antiga FICA encerrada (a guarda impede a colisão com a linha nova)',
  (pg_temp.bs('C', 'sub_R1C')).status = 'ended');
select pg_temp.check('R3: linha pending do novo checkout intacta',
  (select count(*) from billing_subscriptions where business_id = pg_temp.biz('C') and status = 'pending') = 1);

-- ---------------------------------------------------------------- R4 — regressão E5: tardio de assinatura antiga não reativa nada
create temp table r4 (v text);
grant all on r4 to service_role;
insert into r4 select apply_payment_event('asaas', 'confirmed', 'pay_R1D_OLD', pg_temp.biz('D'), 'subscription',
  'essencial', 2990, null, '2027-02-10', '2027-03-10', 'sub_R1D_OLD', now());
select pg_temp.check('R4: confirmação tardia de assinatura antiga vai para conciliação',
  (select v from r4) = 'reconcile_historical_payment');
select pg_temp.check('R4: vigente intocada', pg_temp.substate('D') = (select v from dstate));
select pg_temp.check('R4: linha antiga continua encerrada e a vigente continua ativa',
  (pg_temp.bs('D', 'sub_R1D_OLD')).status = 'ended' and (pg_temp.bs('D', 'sub_R1D_NEW')).status = 'active');
select pg_temp.check('R4: confirmação tardia NÃO concede cota',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_R1D_OLD'));

-- ---------------------------------------------------------------- R5 — canceled preservado (M-1 do scan, fora do escopo da E5.1)
create temp table r5 (v text);
grant all on r5 to service_role;
insert into r5 select apply_payment_event('asaas', 'confirmed', 'pay_R1E_C1', pg_temp.biz('E'), 'subscription',
  'essencial', 2990, null, (current_date - 1), (current_date + interval '1 month')::date, 'sub_R1E', now());
select pg_temp.check('R5: pagamento de assinatura cancelada vai para conciliação (não reativa)',
  (select v from r5) = 'reconcile_canceled_subscription');
select pg_temp.check('R5: assinatura continua canceled', (pg_temp.sub('E')).status = 'canceled');
select pg_temp.check('R5: linha continua encerrada',
  (pg_temp.bs('E', 'sub_R1E')).status = 'ended');
-- (A concessão da cota antes do guarda de canceled é o M-1 do scan, registrado como follow-up:
--  não é tocada por esta etapa; a reassinatura por begin é o caminho, como a E1 provou.)
select pg_temp.check('R5: reassinatura aceita após cancelamento (begin = ok)',
  (select status from begin_subscription_checkout(pg_temp.biz('E'), 'essencial')) = 'ok');

-- ---------------------------------------------------------------- M-3 — pagamento de conta excluída não concede nem reativa
-- (emenda no mesmo pacote E5.1; achado médio M-3 do scan de auditoria completa)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000009a6', '{"business_name":"Reativ F"}'),
  ('00000000-0000-0000-0000-0000000009a7', '{"business_name":"Reativ G"}'),
  ('00000000-0000-0000-0000-0000000009a8', '{"business_name":"Reativ H"}'),
  ('00000000-0000-0000-0000-0000000009a9', '{"business_name":"Reativ I"}');

-- M3-F: pacote de conta excluída → conciliação, fato registrado, sem concessão
update businesses set deleted_at = now() where id = pg_temp.biz('F');
create temp table m3f (v text);
grant all on m3f to service_role;
insert into m3f select apply_payment_event('asaas', 'confirmed', 'pay_R1F_PACK', pg_temp.biz('F'), 'pack',
  'essencial', 800, 5, null, null, null, now());
select pg_temp.check('M3-F: pacote de conta excluída vai para conciliação',
  (select v from m3f) = 'reconcile_deleted_account');
select pg_temp.check('M3-F: fato registrado (pagamento paid)',
  (select status from payments where provider_payment_id = 'pay_R1F_PACK') = 'paid');
select pg_temp.check('M3-F: nenhuma concessão do pacote',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_R1F_PACK'));
select pg_temp.check('M3-F: assinatura segue trialing (sem reativação nem plano)',
  (pg_temp.sub('F')).status = 'trialing');

-- M3-G: assinatura past_due de conta excluída → conciliação, sem reativação nem cota
update subscriptions set status = 'past_due', plan = 'essencial', grace_until = now() - interval '1 hour',
       billing_provider = 'asaas', provider_customer_id = 'cus_R1G', provider_subscription_id = 'sub_R1G'
 where business_id = pg_temp.biz('G');
update businesses set deleted_at = now() where id = pg_temp.biz('G');
create temp table m3g (v text);
grant all on m3g to service_role;
insert into m3g select apply_payment_event('asaas', 'confirmed', 'pay_R1G_C1', pg_temp.biz('G'), 'subscription',
  'essencial', 2990, null, (current_date - 1), (current_date + interval '1 month')::date, 'sub_R1G', now());
select pg_temp.check('M3-G: assinatura de conta excluída vai para conciliação',
  (select v from m3g) = 'reconcile_deleted_account');
select pg_temp.check('M3-G: assinatura segue past_due (sem reativação)',
  (pg_temp.sub('G')).status = 'past_due');
select pg_temp.check('M3-G: nenhuma cota do ciclo concedida',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_R1G_C1'));

-- M3-H: estorno de conta excluída CONTINUA aplicado (dinheiro saindo, não crédito entrando)
update subscriptions set status = 'active', plan = 'essencial', billing_provider = 'asaas',
       provider_customer_id = 'cus_R1H', provider_subscription_id = 'sub_R1H',
       current_period_start = (date '2027-03-10')::timestamp at time zone 'America/Sao_Paulo',
       current_period_end = (date '2027-04-10')::timestamp at time zone 'America/Sao_Paulo'
 where business_id = pg_temp.biz('H');
create temp table m3h (v text);
grant all on m3h to service_role;
insert into m3h select apply_payment_event('asaas', 'confirmed', 'pay_R1H_C1', pg_temp.biz('H'), 'subscription',
  'essencial', 2990, null, '2027-03-10', '2027-04-10', 'sub_R1H', now());
select pg_temp.check('M3-H: confirmação antes da exclusão é aplicada', (select v from m3h) = 'applied');
update businesses set deleted_at = now() where id = pg_temp.biz('H');
create temp table m3h2 (v text);
grant all on m3h2 to service_role;
insert into m3h2 select apply_payment_event('asaas', 'refunded', 'pay_R1H_C1', pg_temp.biz('H'), 'subscription',
  'essencial', 2990, null, '2027-03-10', '2027-04-10', 'sub_R1H', now());
select pg_temp.check('M3-H: estorno de conta excluída continua aplicado', (select v from m3h2) = 'applied');
select pg_temp.check('M3-H: pagamento marcado refunded',
  (select status from payments where provider_payment_id = 'pay_R1H_C1') = 'refunded');
select pg_temp.check('M3-H: saldo restante da concessão revogado',
  exists (select 1 from credit_ledger l join credit_grants g on g.id = l.grant_id join payments p on p.id = g.payment_id
           where p.provider_payment_id = 'pay_R1H_C1' and l.entry_type = 'revoke' and l.amount < 0));

-- M3-I: evento histórico de conta excluída inalterado (ramo C4f não é alcançado pela guarda)
update subscriptions set status = 'active', plan = 'profissional', billing_provider = 'asaas',
       provider_customer_id = 'cus_R1I', provider_subscription_id = 'sub_R1I_NEW',
       current_period_start = (date '2027-03-10')::timestamp at time zone 'America/Sao_Paulo',
       current_period_end = (date '2027-04-10')::timestamp at time zone 'America/Sao_Paulo'
 where business_id = pg_temp.biz('I');
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at, ended_at)
values (pg_temp.biz('I'), 'asaas', 'essencial', 'ended', 'cus_R1I', 'sub_R1I_OLD', (date '2026-11-10')::timestamp at time zone 'America/Sao_Paulo', (date '2027-03-01')::timestamp at time zone 'America/Sao_Paulo'),
       (pg_temp.biz('I'), 'asaas', 'profissional', 'active', 'cus_R1I', 'sub_R1I_NEW', (date '2027-03-01')::timestamp at time zone 'America/Sao_Paulo', null);
insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, period_start, period_end)
values (pg_temp.biz('I'), 'asaas', 'pay_R1I_OLD', 'subscription', 'essencial', 2990, 'pending',
        (date '2027-02-10')::timestamp at time zone 'America/Sao_Paulo',
        (date '2027-03-10')::timestamp at time zone 'America/Sao_Paulo');
create temp table istate (v text);
insert into istate select pg_temp.substate('I');
update businesses set deleted_at = now() where id = pg_temp.biz('I');
create temp table m3i (v text);
grant all on m3i to service_role;
insert into m3i select apply_payment_event('asaas', 'confirmed', 'pay_R1I_OLD', pg_temp.biz('I'), 'subscription',
  'essencial', 2990, null, '2027-02-10', '2027-03-10', 'sub_R1I_OLD', now());
select pg_temp.check('M3-I: confirmação tardia de conta excluída segue o comportamento histórico',
  (select v from m3i) = 'reconcile_historical_payment');
select pg_temp.check('M3-I: vigente intocada', pg_temp.substate('I') = (select v from istate));
select pg_temp.check('M3-I: confirmação tardia NÃO concede cota',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_R1I_OLD'));

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000009a1';
select pg_temp.expect_error('dono não aplica evento de pagamento', $q$select apply_payment_event('asaas', 'confirmed', 'pay_X', pg_temp.biz('A'), 'subscription', 'essencial', 2990, null, current_date, current_date + 30, 'sub_R1A', now())$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não aplica evento de pagamento', $q$select apply_payment_event('asaas', 'confirmed', 'pay_X', pg_temp.biz('A'), 'subscription', 'essencial', 2990, null, current_date, current_date + 30, 'sub_R1A', now())$q$, '42501');
reset role;
