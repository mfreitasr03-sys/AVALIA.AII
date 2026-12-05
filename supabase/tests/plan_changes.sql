-- Testes da troca de plano agendada (C4b-1). Rodado por scripts/test-db.sh.
-- Chamada e conferência em comandos separados (um comando não vê o efeito da própria chamada).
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
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Plano ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.chg(tag text) returns subscription_plan_changes language sql stable as $$
  select * from subscription_plan_changes where business_id = pg_temp.biz($1) order by created_at desc limit 1 $$;
create function pg_temp.ops(tag text) returns bigint language sql stable as $$
  select count(*) from subscription_plan_change_ops o join subscription_plan_changes c on c.id = o.change_id where c.business_id = pg_temp.biz($1) $$;
create temp table r (tag text, status text, change_id uuid);
grant all on r to service_role;
create function pg_temp.req(tag text, plan plan_t, confirm boolean default false) returns void language sql as $$
  insert into r select $1, x.* from request_plan_change(pg_temp.biz($1), $2, $3) x $$;
create function pg_temp.last(tag text) returns r language sql stable as $$ select * from r where r.tag = $1 order by ctid desc limit 1 $$;
create temp table cl (tag text, status text, token uuid, sub text, target int, kind text);
grant all on cl to service_role;
create function pg_temp.claim(tag text) returns void language sql as $$
  insert into cl select $1, x.* from claim_plan_change_sync((pg_temp.chg($1)).id) x $$;
create function pg_temp.lastc(tag text) returns cl language sql stable as $$ select * from cl where cl.tag = $1 order by ctid desc limit 1 $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000005b1', '{"business_name":"Plano A"}'),   -- essencial ativo
  ('00000000-0000-0000-0000-0000000005b2', '{"business_name":"Plano B"}'),   -- profissional ativo
  ('00000000-0000-0000-0000-0000000005b3', '{"business_name":"Plano C"}'),   -- trial
  ('00000000-0000-0000-0000-0000000005b4', '{"business_name":"Plano D"}'),   -- ativo com cancelamento pedido
  ('00000000-0000-0000-0000-0000000005b5', '{"business_name":"Plano E"}');   -- ativo sem vínculo
do $$
declare t text; p plan_t;
begin
  foreach t in array array['A', 'B', 'D'] loop
    p := case when t = 'B' then 'profissional' else 'essencial' end;
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
    values (pg_temp.biz(t), 'asaas', p, 'cus_pc_' || t, 'sub_pc_' || t, 'active', now());
    update subscriptions set status = 'active', plan = p, billing_provider = 'asaas', provider_customer_id = 'cus_pc_' || t,
           provider_subscription_id = 'sub_pc_' || t, current_period_start = now() - interval '5 days', current_period_end = now() + interval '25 days'
     where business_id = pg_temp.biz(t);
  end loop;
end $$;
update subscriptions set cancel_requested_at = now() where business_id = pg_temp.biz('D');
update subscriptions set status = 'active', plan = 'essencial' where business_id = pg_temp.biz('E');

-- ================================================================ pedido
set role service_role;
select pg_temp.req('C', 'profissional', true);
select pg_temp.check('assinatura não ativa (trial) → not_active', (pg_temp.last('C')).status = 'not_active' and pg_temp.chg('C') is null);
select pg_temp.req('D', 'profissional', true);
select pg_temp.check('cancelamento pedido → cancel_requested', (pg_temp.last('D')).status = 'cancel_requested' and pg_temp.chg('D') is null);
select pg_temp.req('E', 'profissional', true);
select pg_temp.check('sem assinatura vinculada → not_linked', (pg_temp.last('E')).status = 'not_linked');
select pg_temp.req('A', 'essencial');
select pg_temp.check('mesmo plano → same_plan', (pg_temp.last('A')).status = 'same_plan');

select pg_temp.req('A', 'profissional', false);
select pg_temp.check('upgrade sem confirmação → confirmation_required, nada gravado',
  (pg_temp.last('A')).status = 'confirmation_required' and pg_temp.chg('A') is null and (pg_temp.sub('A')).pending_plan is null);
select pg_temp.req('A', 'profissional', true);
select pg_temp.check('upgrade confirmado → ok, pedido requested/upgrade com confirmação e preços do catálogo',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.chg('A')).id = (pg_temp.last('A')).change_id
  and (pg_temp.chg('A')).status = 'requested' and (pg_temp.chg('A')).direction = 'upgrade'
  and (pg_temp.chg('A')).confirmed_at is not null and (pg_temp.chg('A')).sync_state = 'pending'
  and (pg_temp.chg('A')).from_price_cents = 2990 and (pg_temp.chg('A')).to_price_cents = 5990
  and (pg_temp.chg('A')).provider_subscription_id = 'sub_pc_A');
select pg_temp.check('upgrade: pending_plan gravado; plano atual intacto (só muda com o pagamento)',
  (pg_temp.sub('A')).pending_plan = 'profissional' and (pg_temp.sub('A')).plan = 'essencial');
select pg_temp.req('A', 'profissional', true);
select pg_temp.check('mesma solicitação repetida → duplicate, mesmo pedido, nada novo',
  (pg_temp.last('A')).status = 'duplicate' and (pg_temp.last('A')).change_id = (pg_temp.chg('A')).id
  and (select count(*) from subscription_plan_changes where business_id = pg_temp.biz('A')) = 1 and pg_temp.ops('A') = 0);
select pg_temp.req('B', 'essencial');
select pg_temp.check('downgrade sem confirmação → ok (confirmação só é exigida no upgrade)',
  (pg_temp.last('B')).status = 'ok' and (pg_temp.chg('B')).direction = 'downgrade' and (pg_temp.chg('B')).confirmed_at is null
  and (pg_temp.sub('B')).pending_plan = 'essencial' and (pg_temp.sub('B')).plan = 'profissional');
reset role;
select pg_temp.expect_error('segundo pedido em aberto no mesmo negócio (índice)',
  $q$insert into subscription_plan_changes (business_id, billing_subscription_id, provider, provider_subscription_id, from_plan, to_plan, direction, from_price_cents, to_price_cents)
     select business_id, billing_subscription_id, provider, provider_subscription_id, to_plan, from_plan, 'downgrade', to_price_cents, from_price_cents from subscription_plan_changes where business_id = pg_temp.biz('A')$q$, '23505');
select pg_temp.expect_error('dados do pedido não mudam', $q$update subscription_plan_changes set to_price_cents = 1 where business_id = pg_temp.biz('A')$q$, '23514');

-- ================================================================ sincronização (reserva + fencing)
set role service_role;
select pg_temp.claim('A');
select pg_temp.check('claim: token, assinatura e alvo = novo preço (apply)',
  (pg_temp.lastc('A')).status = 'claimed' and (pg_temp.lastc('A')).token is not null
  and (pg_temp.lastc('A')).sub = 'sub_pc_A' and (pg_temp.lastc('A')).target = 5990 and (pg_temp.lastc('A')).kind = 'apply');
select pg_temp.claim('A');
select pg_temp.check('segunda sincronização concorrente → in_progress', (pg_temp.lastc('A')).status = 'in_progress');
select pg_temp.check('finish com token errado → lost', finish_plan_change_sync((pg_temp.chg('A')).id, gen_random_uuid(), 5990, 'done') = 'lost');
select pg_temp.check('revert com sincronização em curso → in_progress', revert_plan_change(pg_temp.biz('A'), (pg_temp.chg('A')).id) = 'in_progress');
select finish_plan_change_sync((pg_temp.chg('A')).id, (select token from cl where tag = 'A' and status = 'claimed' order by ctid desc limit 1), 5990, 'uncertain', 'uncertain') as res \gset f1_
select pg_temp.check('timeout (uncertain) registrado, NÃO vira sucesso: continua requested/pending, reserva liberada',
  :'f1_res' = 'recorded' and (pg_temp.chg('A')).status = 'requested' and (pg_temp.chg('A')).sync_state = 'pending'
  and (pg_temp.chg('A')).sync_token is null and pg_temp.ops('A') = 1);
select pg_temp.claim('A');
select finish_plan_change_sync((pg_temp.chg('A')).id, (pg_temp.lastc('A')).token, 5990, 'done') as res \gset f2_
select pg_temp.check('nova tentativa confirmada → synced; tentativas registradas',
  :'f2_res' = 'recorded' and (pg_temp.chg('A')).status = 'synced' and (pg_temp.chg('A')).sync_state = 'done'
  and (pg_temp.chg('A')).synced_at is not null and (pg_temp.chg('A')).sync_attempts = 2 and pg_temp.ops('A') = 2);
select pg_temp.claim('A');
select pg_temp.check('já confirmado → nothing (repetição não gera operação)', (pg_temp.lastc('A')).status = 'nothing' and pg_temp.ops('A') = 2);
reset role;

-- recusa definitiva → failed; só sai com nova tentativa manual
set role service_role;
select pg_temp.claim('B');
select finish_plan_change_sync((pg_temp.chg('B')).id, (pg_temp.lastc('B')).token, 2990, 'refused', 'rejected (HTTP 400)');
select pg_temp.check('recusa → failed', (pg_temp.chg('B')).sync_state = 'failed' and (pg_temp.chg('B')).status = 'requested');
select pg_temp.claim('B');
select pg_temp.check('failed não é reservado automaticamente', (pg_temp.lastc('B')).status = 'nothing');
select pg_temp.check('retry manual libera', retry_plan_change_sync((pg_temp.chg('B')).id));
select pg_temp.claim('B');
select pg_temp.check('após retry: reservado de novo', (pg_temp.lastc('B')).status = 'claimed');
select finish_plan_change_sync((pg_temp.chg('B')).id, (pg_temp.lastc('B')).token, 2990, 'done');
reset role;

-- ================================================================ aplicação pelo pagamento (trigger)
update subscriptions set plan = 'profissional', pending_plan = null where business_id = pg_temp.biz('A');
select pg_temp.check('novo plano atual (pagamento confirmado) → pedido applied',
  (pg_temp.chg('A')).status = 'applied' and (pg_temp.chg('A')).applied_at is not null);
set role service_role;
select pg_temp.check('reversão depois de aplicado → already_applied', revert_plan_change(pg_temp.biz('A'), (pg_temp.chg('A')).id) = 'already_applied');
reset role;

-- ================================================================ reversão
-- B (downgrade synced): reverter antes de pagar o novo valor
set role service_role;
select revert_plan_change(pg_temp.biz('B'), (pg_temp.chg('B')).id) as res \gset v1_
select pg_temp.check('reversão iniciada → reverting, sincronização pendente, pending_plan PRESERVADO (novo valor ainda aceito)',
  :'v1_res' = 'ok' and (pg_temp.chg('B')).status = 'reverting' and (pg_temp.chg('B')).sync_state = 'pending'
  and (pg_temp.sub('B')).pending_plan = 'essencial' and (pg_temp.sub('B')).plan = 'profissional');
select pg_temp.claim('B');
select pg_temp.check('reversão: alvo = preço anterior (revert)', (pg_temp.lastc('B')).target = 5990 and (pg_temp.lastc('B')).kind = 'revert');
select finish_plan_change_sync((pg_temp.chg('B')).id, (pg_temp.lastc('B')).token, 5990, 'done');
select pg_temp.check('reversão confirmada → reverted e só então pending_plan limpo',
  (pg_temp.chg('B')).status = 'reverted' and (pg_temp.chg('B')).reverted_at is not null and (pg_temp.sub('B')).pending_plan is null);
select pg_temp.req('B', 'essencial');
select pg_temp.check('depois de revertido, novo pedido é aceito', (pg_temp.last('B')).status = 'ok' and (pg_temp.last('B')).change_id <> (select change_id from r where tag = 'B' order by ctid limit 1));
reset role;
-- B: pagamento com o novo valor já registrado → reversão recusada
insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, period_start, period_end, paid_at)
values (pg_temp.biz('B'), 'asaas', 'pay_B_new', 'subscription', 'essencial', 2990, 'paid', now() + interval '25 days', now() + interval '55 days', now());
set role service_role;
select pg_temp.check('reversão depois do pagamento do novo valor → new_value_paid, nada muda',
  revert_plan_change(pg_temp.biz('B'), (pg_temp.chg('B')).id) = 'new_value_paid');
select pg_temp.check('pedido continua aberto e pending_plan intacto', (pg_temp.chg('B')).status = 'requested' and (pg_temp.sub('B')).pending_plan = 'essencial');
reset role;
-- Resultado de sincronização antiga depois de reversão: descartado (stale) e registrado
set role service_role;
select pg_temp.req('D', 'profissional', true); -- ainda bloqueado
reset role;
update subscriptions set cancel_requested_at = null where business_id = pg_temp.biz('D');
set role service_role;
select pg_temp.req('D', 'profissional', true);
select pg_temp.claim('D');
reset role;
create temp table old_tok as select (pg_temp.lastc('D')).token as t;
grant all on old_tok to service_role;
update subscription_plan_changes set sync_locked_until = now() - interval '1 second' where business_id = pg_temp.biz('D');
set role service_role;
select revert_plan_change(pg_temp.biz('D'), (pg_temp.chg('D')).id);
select pg_temp.check('sincronização antiga após reversão → lost (token invalidado), nada aplicado',
  finish_plan_change_sync((pg_temp.chg('D')).id, (select t from old_tok), 5990, 'done') = 'lost' and (pg_temp.chg('D')).status = 'reverting');
select pg_temp.claim('D');
select finish_plan_change_sync((pg_temp.chg('D')).id, (pg_temp.lastc('D')).token, 5990, 'done') as res \gset s1_
select pg_temp.check('resultado com alvo antigo durante reversão → stale (registrado, sem efeito)',
  :'s1_res' = 'stale' and (pg_temp.chg('D')).status = 'reverting' and (pg_temp.chg('D')).sync_state = 'pending');
reset role;

-- ================================================================ correção: corrida reversão × pagamento × sincronização
insert into auth.users values
  ('00000000-0000-0000-0000-0000000005c1', '{"business_name":"Plano R"}'),
  ('00000000-0000-0000-0000-0000000005c2', '{"business_name":"Plano S"}');
do $$
declare t text;
begin
  foreach t in array array['R', 'S'] loop
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
    values (pg_temp.biz(t), 'asaas', 'profissional', 'cus_pc_' || t, 'sub_pc_' || t, 'active', now());
    update subscriptions set status = 'active', plan = 'profissional', billing_provider = 'asaas', provider_customer_id = 'cus_pc_' || t,
           provider_subscription_id = 'sub_pc_' || t, current_period_start = sp_midnight('2027-01-10'), current_period_end = sp_midnight('2027-02-10')
     where business_id = pg_temp.biz(t);
  end loop;
end $$;
create function pg_temp.pay(tag text, pay_id text) returns text language sql as $$
  select apply_payment_event('asaas', 'confirmed', $2, pg_temp.biz($1), 'subscription', 'essencial', 2990, null,
                             '2027-02-10', '2027-03-10', 'sub_pc_' || $1) $$;

-- S: recusa e timeout na reversão preservam o pending_plan
set role service_role;
select pg_temp.req('S', 'essencial');
select pg_temp.claim('S');
select finish_plan_change_sync((pg_temp.chg('S')).id, (pg_temp.lastc('S')).token, 2990, 'done');
select revert_plan_change(pg_temp.biz('S'), (pg_temp.chg('S')).id);
select pg_temp.claim('S');
select finish_plan_change_sync((pg_temp.chg('S')).id, (pg_temp.lastc('S')).token, 5990, 'uncertain', 'uncertain');
select pg_temp.check('timeout na reversão: continua reverting/pending e pending_plan preservado',
  (pg_temp.chg('S')).status = 'reverting' and (pg_temp.chg('S')).sync_state = 'pending' and (pg_temp.sub('S')).pending_plan = 'essencial');
select pg_temp.claim('S');
select finish_plan_change_sync((pg_temp.chg('S')).id, (pg_temp.lastc('S')).token, 5990, 'refused', 'rejected (HTTP 400)');
select pg_temp.check('recusa na reversão: failed e pending_plan preservado',
  (pg_temp.chg('S')).status = 'reverting' and (pg_temp.chg('S')).sync_state = 'failed' and (pg_temp.sub('S')).pending_plan = 'essencial');
-- pagamento do novo valor depois da reversão recusada: aceito, com franquia
select pg_temp.pay('S', 'pay_pc_S_new') as res \gset p0_
select pg_temp.check('pagamento após reversão recusada → applied com franquia (não reconcile_unexpected_plan)',
  :'p0_res' = 'applied' and (pg_temp.sub('S')).plan = 'essencial'
  and exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_pc_S_new' and g.quantity = 20));
select pg_temp.check('pedido em reverting vira applied; nova sincronização com o valor aplicado pendente',
  (pg_temp.chg('S')).status = 'applied' and (pg_temp.chg('S')).sync_state = 'pending');
reset role;

-- R: pagamento confirmado durante a reversão em andamento (PUT antigo já enviado)
set role service_role;
select pg_temp.req('R', 'essencial');
select pg_temp.claim('R');
select finish_plan_change_sync((pg_temp.chg('R')).id, (pg_temp.lastc('R')).token, 2990, 'done');
select revert_plan_change(pg_temp.biz('R'), (pg_temp.chg('R')).id);
select pg_temp.claim('R'); -- reversão reserva e "envia" o PUT do valor antigo (5990)
reset role;
create temp table rev_tok as select (pg_temp.lastc('R')).token as t, (pg_temp.chg('R')).sync_locked_until as lu;
grant all on rev_tok to service_role;
set role service_role;
select pg_temp.pay('R', 'pay_pc_R_new') as res \gset p1_
select pg_temp.check('pagamento durante a reversão → applied com franquia, plano aplicado, pending_plan limpo pela C3',
  :'p1_res' = 'applied' and (pg_temp.sub('R')).plan = 'essencial' and (pg_temp.sub('R')).pending_plan is null
  and exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_pc_R_new'));
select pg_temp.check('pedido reverting → applied; token da reversão invalidado; prazo da reserva antiga mantido; sincronização pendente',
  (pg_temp.chg('R')).status = 'applied' and (pg_temp.chg('R')).sync_token is null
  and (pg_temp.chg('R')).sync_locked_until = (select lu from rev_tok) and (pg_temp.chg('R')).sync_state = 'pending');
select pg_temp.check('resultado atrasado da reversão (done) → lost, estado novo intacto',
  finish_plan_change_sync((pg_temp.chg('R')).id, (select t from rev_tok), 5990, 'done') = 'lost'
  and (pg_temp.chg('R')).status = 'applied' and (pg_temp.sub('R')).pending_plan is null);
select pg_temp.claim('R');
select pg_temp.check('nova sincronização espera o PUT antigo: reserva antiga ainda vigente → in_progress', (pg_temp.lastc('R')).status = 'in_progress');
reset role;
update subscription_plan_changes set sync_locked_until = now() - interval '1 second' where business_id = pg_temp.biz('R');
set role service_role;
select pg_temp.claim('R');
select pg_temp.check('prazo vencido: nova sincronização com o valor do plano aplicado (apply 2990)',
  (pg_temp.lastc('R')).status = 'claimed' and (pg_temp.lastc('R')).kind = 'apply' and (pg_temp.lastc('R')).target = 2990);
select pg_temp.req('R', 'profissional', true);
select pg_temp.check('novo pedido bloqueado enquanto a sincronização do aplicado não confirma → change_pending',
  (pg_temp.last('R')).status = 'change_pending' and (pg_temp.last('R')).change_id = (pg_temp.chg('R')).id);
select finish_plan_change_sync((pg_temp.chg('R')).id, (pg_temp.lastc('R')).token, 2990, 'done') as res \gset f9_
select pg_temp.check('sincronização do aplicado confirmada → applied/done; pending_plan não mexido',
  :'f9_res' = 'recorded' and (pg_temp.chg('R')).status = 'applied' and (pg_temp.chg('R')).sync_state = 'done' and (pg_temp.sub('R')).pending_plan is null);
select pg_temp.claim('R');
select pg_temp.check('repetição: nada a sincronizar; operações registradas sem duplicar', (pg_temp.lastc('R')).status = 'nothing'
  and (select array_agg(kind || ':' || outcome order by o.id) from subscription_plan_change_ops o where o.change_id = (pg_temp.chg('R')).id)
      = array['apply:done', 'apply:done']); -- resultado atrasado da reversão (lost) não grava nada
select pg_temp.check('pagamento repetido → duplicate, sem nova franquia', pg_temp.pay('R', 'pay_pc_R_new') = 'duplicate');
reset role;

-- ================================================================ revisão final: quarentena e reabertura manual
-- S: aplicado depois de reversão incerta (ops: revert/uncertain e revert/refused) → quarentena de 1 hora
set role service_role;
select pg_temp.claim('S');
select pg_temp.check('quarentena: reversão incerta há menos de 1 hora → quarantine, sem reservar',
  (pg_temp.lastc('S')).status = 'quarantine' and (pg_temp.chg('S')).sync_token is null and (pg_temp.chg('S')).sync_locked_until is null
  and plan_change_quarantine_until((pg_temp.chg('S')).id) > now());
select pg_temp.check('quarentena não muda plano, pending_plan nem franquias',
  (pg_temp.sub('S')).plan = 'essencial' and (pg_temp.sub('S')).pending_plan is null
  and (select count(*) from credit_grants where business_id = pg_temp.biz('S') and source = 'plan_cycle') = 1);
reset role;
update subscription_plan_change_ops set created_at = now() - interval '59 minutes' where change_id = (pg_temp.chg('S')).id and kind = 'revert';
set role service_role;
select pg_temp.claim('S');
select pg_temp.check('quarentena: 59 minutos → ainda quarantine', (pg_temp.lastc('S')).status = 'quarantine');
reset role;
update subscription_plan_change_ops set created_at = now() - interval '61 minutes' where change_id = (pg_temp.chg('S')).id and kind = 'revert';
set role service_role;
select pg_temp.claim('S');
select pg_temp.check('quarentena: depois de 1 hora → sincronização normal (apply, valor do plano aplicado)',
  (pg_temp.lastc('S')).status = 'claimed' and (pg_temp.lastc('S')).kind = 'apply' and (pg_temp.lastc('S')).target = 2990);
select finish_plan_change_sync((pg_temp.chg('S')).id, (pg_temp.lastc('S')).token, 2990, 'done');
reset role;
-- pedido aplicado SEM reversão incerta (A): reabrir não entra em quarentena

-- R (applied/done): reabertura manual
reset role;
create temp table r_before as select (select count(*) from subscription_plan_change_ops where change_id = (pg_temp.chg('R')).id) as ops,
  (select array_agg(row(o.id, o.kind, o.target_cents, o.outcome, o.error, o.created_at)::text order by o.id)
     from subscription_plan_change_ops o where o.change_id = (pg_temp.chg('R')).id) as ops_rows,
  (pg_temp.sub('R')).plan as plan, (select count(*) from credit_grants where business_id = pg_temp.biz('R')) as grants;
grant all on r_before to service_role;
set role service_role;
select pg_temp.check('reabrir pedido não aplicado (B em requested) → not_applicable',
  reopen_plan_change_sync((pg_temp.chg('B')).id) = 'not_applicable');
select pg_temp.check('reabrir pedido inexistente → not_found', reopen_plan_change_sync(gen_random_uuid()) = 'not_found');
reset role;
-- reserva vigente impede a reabertura
update subscription_plan_changes set sync_locked_until = now() + interval '1 minute' where id = (pg_temp.chg('R')).id;
set role service_role;
select pg_temp.check('reserva vigente → locked, nada muda', reopen_plan_change_sync((pg_temp.chg('R')).id) = 'locked' and (pg_temp.chg('R')).sync_state = 'done');
reset role;
-- atomicidade: se o registro da reabertura falhar, a reabertura também é desfeita
alter table subscription_plan_change_ops add constraint test_block_reopen check (kind <> 'reopen') not valid;
update subscription_plan_changes set sync_locked_until = null where id = (pg_temp.chg('R')).id;
set role service_role;
select pg_temp.expect_error('falha ao registrar a reabertura aborta a operação', $q$select reopen_plan_change_sync((pg_temp.chg('R')).id)$q$, '23514');
select pg_temp.check('atomicidade: nada reaberto e nenhum registro novo',
  (pg_temp.chg('R')).sync_state = 'done' and (pg_temp.chg('R')).sync_reopened_at is null
  and (select count(*) from subscription_plan_change_ops where change_id = (pg_temp.chg('R')).id) = (select ops from r_before));
reset role;
alter table subscription_plan_change_ops drop constraint test_block_reopen;
-- execução antiga com reserva vencida e token ainda presente
update subscription_plan_changes set sync_token = gen_random_uuid(), sync_locked_until = now() - interval '1 second' where id = (pg_temp.chg('R')).id;
create temp table stale_rtok as select (pg_temp.chg('R')).sync_token as t;
grant all on stale_rtok to service_role;
set role service_role;
select reopen_plan_change_sync((pg_temp.chg('R')).id) as res \gset o1_
select pg_temp.check('reabertura: applied/pending, token invalidado, data registrada',
  :'o1_res' = 'reopened' and (pg_temp.chg('R')).status = 'applied' and (pg_temp.chg('R')).sync_state = 'pending'
  and (pg_temp.chg('R')).sync_token is null and (pg_temp.chg('R')).sync_reopened_at is not null);
select pg_temp.check('reabertura registrada no histórico: pedido, tipo reopen, alvo e momento (sem operador)',
  (select count(*) from subscription_plan_change_ops where change_id = (pg_temp.chg('R')).id) = (select ops from r_before) + 1
  and exists (select 1 from subscription_plan_change_ops o
               where o.change_id = (pg_temp.chg('R')).id and o.kind = 'reopen' and o.outcome = 'reopened'
                 and o.target_cents = (pg_temp.chg('R')).to_price_cents and o.error is null
                 and o.created_at = (pg_temp.chg('R')).sync_reopened_at));
select pg_temp.check('registros anteriores preservados (idênticos)',
  (select array_agg(row(o.id, o.kind, o.target_cents, o.outcome, o.error, o.created_at)::text order by o.id)
     from subscription_plan_change_ops o where o.change_id = (pg_temp.chg('R')).id and o.kind <> 'reopen') = (select ops_rows from r_before));
select pg_temp.check('reabertura preserva plano e franquias',
  true
  and (pg_temp.sub('R')).plan = (select plan from r_before) and (pg_temp.sub('R')).pending_plan is null
  and (select count(*) from credit_grants where business_id = pg_temp.biz('R')) = (select grants from r_before));
select pg_temp.check('execução anterior não finaliza a operação reaberta (fencing) → lost',
  finish_plan_change_sync((pg_temp.chg('R')).id, (select t from stale_rtok), 2990, 'done') = 'lost' and (pg_temp.chg('R')).sync_state = 'pending');
select pg_temp.check('reabrir de novo (já pendente) → not_applicable, sem novo registro',
  reopen_plan_change_sync((pg_temp.chg('R')).id) = 'not_applicable'
  and (select count(*) from subscription_plan_change_ops where change_id = (pg_temp.chg('R')).id and kind = 'reopen') = 1);
select pg_temp.claim('R');
select pg_temp.check('reaberto: sem reversão incerta não há quarentena; reserva apply com o valor aplicado',
  (pg_temp.lastc('R')).status = 'claimed' and (pg_temp.lastc('R')).kind = 'apply' and (pg_temp.lastc('R')).target = 2990);
select finish_plan_change_sync((pg_temp.chg('R')).id, (pg_temp.lastc('R')).token, 2990, 'done') as res \gset o2_
select pg_temp.check('sincronização reaberta confirmada → applied/done', :'o2_res' = 'recorded' and (pg_temp.chg('R')).sync_state = 'done');
reset role;

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000005b1';
select pg_temp.expect_error('dono pede troca direto', $q$select * from request_plan_change(pg_temp.biz('A'), 'essencial', true)$q$, '42501');
select pg_temp.expect_error('dono reverte direto', $q$select revert_plan_change(pg_temp.biz('A'), gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono reserva sincronização', $q$select * from claim_plan_change_sync(gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono registra resultado', $q$select finish_plan_change_sync(gen_random_uuid(), gen_random_uuid(), 1, 'done')$q$, '42501');
select pg_temp.expect_error('dono lê histórico', $q$select * from subscription_plan_changes$q$, '42501');
select pg_temp.expect_error('dono reabre sincronização', $q$select reopen_plan_change_sync(gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono consulta quarentena', $q$select plan_change_quarantine_until(gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono lê operações', $q$select * from subscription_plan_change_ops$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon reabre sincronização', $q$select reopen_plan_change_sync(gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('anon pede troca', $q$select * from request_plan_change(gen_random_uuid(), 'essencial', true)$q$, '42501');
reset role;
set role service_role;
select pg_temp.expect_error('service_role não grava pedido direto', $q$update subscription_plan_changes set status = 'applied'$q$, '42501');
reset role;
