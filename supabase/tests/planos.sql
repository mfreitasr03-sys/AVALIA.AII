-- Testes das telas de planos e cobrança (E9): mitigações no servidor.
--   (a) M-1 da auditoria E8: reversão recusa com a trava de efetivação vigente
--       ('effectuation_in_progress'); o finish com 'lost' por mudança de direção registra
--       op 'uncertain' (e limpa a trava); o 'lost' por token divergente continua silencioso.
--   (b) M1 da auditoria E5.1: descarte do checkout não concluído (abandon_pending_checkout).
-- Rodado por scripts/test-db.sh (seção após a efetivação).
--
-- Nota de isolamento: as fixtures usam negócios próprios ('Pla A'...'Pla K') e ids de provedor
-- próprios ('sub_pla_*') — nenhum arquivo anterior grava a trava de efetivação nem linhas
-- `pending` de billing_subscriptions para esses negócios. O lifecycle não é rodado aqui.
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
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Pla ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.ts(d date) returns timestamptz language sql stable as $$ select sp_midnight($1) $$;
create function pg_temp.uncertain_ops(tag text) returns bigint language sql stable as $$
  select count(*) from subscription_cancellation_ops
   where business_id = pg_temp.biz($1) and kind = 'effectuate' and outcome = 'uncertain' $$;
create function pg_temp.all_ops(tag text) returns bigint language sql stable as $$
  select count(*) from subscription_cancellation_ops where business_id = pg_temp.biz($1) $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-000000000e21', '{"business_name":"Pla A"}'),
  ('00000000-0000-0000-0000-000000000e22', '{"business_name":"Pla B"}'),
  ('00000000-0000-0000-0000-000000000e23', '{"business_name":"Pla C"}'),
  ('00000000-0000-0000-0000-000000000e24', '{"business_name":"Pla D"}'),
  ('00000000-0000-0000-0000-000000000e25', '{"business_name":"Pla E"}'),
  ('00000000-0000-0000-0000-000000000e26', '{"business_name":"Pla F"}'),
  ('00000000-0000-0000-0000-000000000e27', '{"business_name":"Pla G"}'),
  ('00000000-0000-0000-0000-000000000e28', '{"business_name":"Pla H"}'),
  ('00000000-0000-0000-0000-000000000e29', '{"business_name":"Pla I"}'),
  ('00000000-0000-0000-0000-000000000e2a', '{"business_name":"Pla J"}'),
  ('00000000-0000-0000-0000-000000000e2b', '{"business_name":"Pla K"}');
-- Ciclo vigente: começou há 10 dias, termina daqui a 20 dias
-- A/B/C/D/H: assinatura ativa vinculada (linha 'active')
do $$
declare t text;
begin
  foreach t in array array['A', 'B', 'C', 'D', 'H'] loop
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
    values (pg_temp.biz(t), 'asaas', 'essencial', 'cus_pla_' || t, 'sub_pla_' || t, 'active', now());
    update subscriptions set status = 'active', plan = 'essencial', billing_provider = 'asaas',
           provider_customer_id = 'cus_pla_' || t, provider_subscription_id = 'sub_pla_' || t,
           current_period_start = pg_temp.ts(current_date - 10), current_period_end = pg_temp.ts(current_date + 20)
     where business_id = pg_temp.biz(t);
  end loop;
end $$;
-- I/K: estado M1 da E5.1 — assinatura reativada pelo pagamento tardio com o checkout em voo:
-- a assinatura volta para 'active' (com o id do provedor antigo), a linha antiga segue 'ended'
-- (a reativação da linha é recusada quando há outra linha aberta — billing_subscriptions_open_uq)
-- e a linha 'pending' do checkout segue aberta. Não há linha 'active'.
do $$
declare t text;
begin
  foreach t in array array['I', 'K'] loop
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at, ended_at)
    values (pg_temp.biz(t), 'asaas', 'essencial', 'cus_pla_' || t, 'sub_pla_' || t || '_OLD', 'ended', pg_temp.ts(current_date - 40), pg_temp.ts(current_date - 10));
    update subscriptions set status = 'active', plan = 'essencial', billing_provider = 'asaas',
           provider_customer_id = 'cus_pla_' || t, provider_subscription_id = 'sub_pla_' || t || '_OLD',
           current_period_start = pg_temp.ts(current_date - 10), current_period_end = pg_temp.ts(current_date + 20)
     where business_id = pg_temp.biz(t);
  end loop;
end $$;
-- A/B/D: pedido pendente sem confirmação (cancel_at = hoje+20)
update subscriptions set cancel_requested_at = now(), cancel_at = current_date + 20
 where business_id in (pg_temp.biz('A'), pg_temp.biz('B'), pg_temp.biz('D'));
-- C: pedido revertido com flag (para o finish da cleanup)
update subscriptions set cancel_provider_confirmed_at = now() - interval '1 hour'
 where business_id = pg_temp.biz('C');
-- Linhas 'pending' (checkout em voo) de E/F/G/I/J/K
insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, status, checkout_locked_until)
values (pg_temp.biz('E'), 'asaas', 'essencial', 'cus_pla_E', 'pending', now() - interval '1 second'),
       (pg_temp.biz('F'), 'asaas', 'essencial', 'cus_pla_F', 'pending', now() + interval '60 seconds'),
       (pg_temp.biz('G'), 'asaas', 'essencial', 'cus_pla_G', 'pending', now() - interval '1 second'),
       (pg_temp.biz('I'), 'asaas', 'essencial', 'cus_pla_I', 'pending', now() - interval '1 second'),
       (pg_temp.biz('J'), 'asaas', 'essencial', 'cus_pla_J', 'pending', now() - interval '1 second'),
       (pg_temp.biz('K'), 'asaas', 'essencial', 'cus_pla_K', 'pending', now() - interval '1 second');
update billing_subscriptions set subscription_create_started_at = now() where business_id = pg_temp.biz('G');
-- pending_plan: E e I do próprio checkout; J de outro plano (não é deste checkout); K da troca aberta
update subscriptions set pending_plan = 'essencial' where business_id in (pg_temp.biz('E'), pg_temp.biz('I'), pg_temp.biz('K'));
update subscriptions set pending_plan = 'profissional' where business_id = pg_temp.biz('J');
-- K: troca de plano aberta (requested) sobre a linha antiga — a guarda do descarte só verifica
-- a existência de uma troca aberta para o negócio, não a linha referenciada
insert into subscription_plan_changes (business_id, billing_subscription_id, provider, provider_subscription_id,
  from_plan, to_plan, direction, from_price_cents, to_price_cents, confirmed_at)
values (pg_temp.biz('K'),
  (select id from billing_subscriptions where business_id = pg_temp.biz('K') and status = 'ended'),
  'asaas', 'sub_pla_K_OLD', 'essencial', 'profissional', 'upgrade', 2990, 5990, now());

set role service_role;

-- ================================================================ (a) guarda da reversão (M-1, E8)
do $$
declare r record; f text;
begin
  select * into r from claim_cancel_effectuation(pg_temp.biz('A'));
  perform pg_temp.check('A: claim ok/effectuate com token', r.status = 'ok' and r.direction = 'effectuate' and r.token is not null);
  perform pg_temp.check('A: reversão com a trava vigente → effectuation_in_progress',
    revert_subscription_cancellation(pg_temp.biz('A')) = 'effectuation_in_progress');
  perform pg_temp.check('A: pedido segue (nada foi revertido)',
    (select cancel_requested_at is not null from subscriptions where business_id = pg_temp.biz('A')));
  -- Trava vencida: a reversão sucede
  update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second' where business_id = pg_temp.biz('A');
  perform pg_temp.check('A: reversão após a trava vencer → ok',
    revert_subscription_cancellation(pg_temp.biz('A')) = 'ok');
  perform pg_temp.check('A: pedido limpo após a reversão',
    (select cancel_requested_at is null and cancel_at is null from subscriptions where business_id = pg_temp.biz('A')));
end $$;

-- ================================================================ (a) finish 'lost' por mudança de direção registra op 'uncertain'
do $$
declare r record; f text;
begin
  -- B: effectuate com pedido revertido no meio do caminho (trava já vencida)
  select * into r from claim_cancel_effectuation(pg_temp.biz('B'));
  perform pg_temp.check('B: claim ok/effectuate com token', r.status = 'ok' and r.direction = 'effectuate' and r.token is not null);
  update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second' where business_id = pg_temp.biz('B');
  perform pg_temp.check('B: reversão após a trava vencer → ok',
    revert_subscription_cancellation(pg_temp.biz('B')) = 'ok');
  f := finish_cancel_effectuation(pg_temp.biz('B'), r.token, 'effectuate', 'done', null, '{"direction":"effectuate"}'::jsonb);
  perform pg_temp.check('B: finish com direção mudada → lost', f = 'lost');
  perform pg_temp.check('B: op uncertain registrada (corrida visível em ops)', pg_temp.uncertain_ops('B') = 1);
  perform pg_temp.check('B: op uncertain explica a corrida',
    exists (select 1 from subscription_cancellation_ops
             where business_id = pg_temp.biz('B') and outcome = 'uncertain'
               and error like '%direção mudou%'));
  perform pg_temp.check('B: trava travada foi liberada',
    (select cancel_effectuate_locked_until is null and cancel_effectuate_token is null
       from subscriptions where business_id = pg_temp.biz('B')));
  perform pg_temp.check('B: claim depois da corrida → nothing (pedido nulo + flag nulo)',
    (select status from claim_cancel_effectuation(pg_temp.biz('B'))) = 'nothing');

  -- C: cleanup com pedido novo no meio do caminho (auto-cura: o novo pedido pode ser efetivado)
  select * into r from claim_cancel_effectuation(pg_temp.biz('C'));
  perform pg_temp.check('C: claim ok/cleanup com token', r.status = 'ok' and r.direction = 'cleanup' and r.token is not null);
  perform pg_temp.check('C: pedido novo → ok (limpa o flag)',
    (select status from request_subscription_cancellation(pg_temp.biz('C'))) = 'ok');
  perform pg_temp.check('C: flag limpo pelo pedido novo',
    (select cancel_provider_confirmed_at is null from subscriptions where business_id = pg_temp.biz('C')));
  f := finish_cancel_effectuation(pg_temp.biz('C'), r.token, 'cleanup', 'done', null, '{"direction":"cleanup"}'::jsonb);
  perform pg_temp.check('C: finish com direção mudada → lost', f = 'lost');
  perform pg_temp.check('C: op uncertain registrada', pg_temp.uncertain_ops('C') = 1);
  perform pg_temp.check('C: claim depois da corrida → ok/effectuate (o pedido novo se efetiva)',
    (select status = 'ok' and direction = 'effectuate' from claim_cancel_effectuation(pg_temp.biz('C'))) is true);
  update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null
   where business_id = pg_temp.biz('C');

  -- D: 'lost' por token divergente continua silencioso (outra execução é dona da reserva)
  select * into r from claim_cancel_effectuation(pg_temp.biz('D'));
  perform pg_temp.check('D: claim ok/effectuate com token', r.status = 'ok' and r.direction = 'effectuate' and r.token is not null);
  update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second' where business_id = pg_temp.biz('D');
  declare r2 record;
  begin
    select * into r2 from claim_cancel_effectuation(pg_temp.biz('D'));
    perform pg_temp.check('D: segundo claim assume a reserva (token novo)',
      r2.status = 'ok' and r2.token is not null and r2.token is distinct from r.token);
  end;
  f := finish_cancel_effectuation(pg_temp.biz('D'), r.token, 'effectuate', 'done', null, null);
  perform pg_temp.check('D: finish com token antigo → lost', f = 'lost');
  perform pg_temp.check('D: nenhuma op registrada (silencioso, como antes)', pg_temp.all_ops('D') = 0);
  update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null
   where business_id = pg_temp.biz('D');
end $$;

-- ================================================================ (b) descarte do checkout (M1, E5.1)
select pg_temp.check('E: descarte com reserva vencida e sem marcador → ok',
  abandon_pending_checkout(pg_temp.biz('E')) = 'ok');
select pg_temp.check('E: linha encerrada com ended_at',
  (select status = 'ended' and ended_at is not null from billing_subscriptions
    where business_id = pg_temp.biz('E') and plan = 'essencial' and status = 'ended') is true);
select pg_temp.check('E: pending_plan deste checkout limpo',
  (select pending_plan is null from subscriptions where business_id = pg_temp.biz('E')));
select pg_temp.check('E: segundo descarte → not_open',
  abandon_pending_checkout(pg_temp.biz('E')) = 'not_open');

select pg_temp.check('F: reserva vigente → in_progress',
  abandon_pending_checkout(pg_temp.biz('F')) = 'in_progress');
select pg_temp.check('F: linha segue pending',
  (select status = 'pending' from billing_subscriptions where business_id = pg_temp.biz('F')) is true);

select pg_temp.check('G: marcador recente → too_recent',
  abandon_pending_checkout(pg_temp.biz('G')) = 'too_recent');
select pg_temp.check('G: linha segue pending',
  (select status = 'pending' from billing_subscriptions where business_id = pg_temp.biz('G')) is true);
update billing_subscriptions set subscription_create_started_at = now() - interval '2 hours'
 where business_id = pg_temp.biz('G');
select pg_temp.check('G: marcador com mais de 1h → ok',
  abandon_pending_checkout(pg_temp.biz('G')) = 'ok');

select pg_temp.check('H: sem linha pending → not_open',
  abandon_pending_checkout(pg_temp.biz('H')) = 'not_open');

select pg_temp.check('I: estado M1 (ativa + checkout em voo) → ok',
  abandon_pending_checkout(pg_temp.biz('I')) = 'ok');
select pg_temp.check('I: linha pending encerrada; linha antiga segue ended',
  (select count(*) from billing_subscriptions where business_id = pg_temp.biz('I') and status = 'ended') = 2);
select pg_temp.check('I: pending_plan limpo; assinatura segue ativa e vinculada (id antigo)',
  (select pending_plan is null and status = 'active' and provider_subscription_id = 'sub_pla_I_OLD'
     from subscriptions where business_id = pg_temp.biz('I')));

select pg_temp.check('J: pending_plan de outro plano não é limpo',
  abandon_pending_checkout(pg_temp.biz('J')) = 'ok');
select pg_temp.check('J: pending_plan segue profissional',
  (select pending_plan = 'profissional' from subscriptions where business_id = pg_temp.biz('J')));

select pg_temp.check('K: troca aberta → pending_plan preservado',
  abandon_pending_checkout(pg_temp.biz('K')) = 'ok');
select pg_temp.check('K: pending_plan segue essencial (é da troca)',
  (select pending_plan = 'essencial' from subscriptions where business_id = pg_temp.biz('K')));

select pg_temp.check('descarte de negócio desconhecido → unknown_business',
  abandon_pending_checkout('00000000-0000-0000-0000-000000000000') = 'unknown_business');

-- ================================================================ permissões
reset role;
set role authenticated;
select pg_temp.expect_error('dono não chama abandon_pending_checkout',
  $q$select abandon_pending_checkout(pg_temp.biz('E'))$q$, '42501');
select pg_temp.expect_error('dono não chama revert_subscription_cancellation',
  $q$select revert_subscription_cancellation(pg_temp.biz('A'))$q$, '42501');
select pg_temp.expect_error('dono não chama finish_cancel_effectuation',
  $q$select finish_cancel_effectuation(pg_temp.biz('A'), 'x', 'effectuate', 'done')$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não chama abandon_pending_checkout',
  $q$select abandon_pending_checkout(pg_temp.biz('E'))$q$, '42501');
reset role;
