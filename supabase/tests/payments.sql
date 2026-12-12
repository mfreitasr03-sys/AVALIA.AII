-- Testes das regras financeiras (C2): plan_credits, apply_payment_event, tolerância e permissões.
-- Rodado por scripts/test-db.sh. Cada verificação levanta exceção se o resultado não for o esperado.

create function pg_temp.check(label text, ok boolean) returns void language plpgsql as $$
begin
  if not ok then raise exception 'FALHA: %', label; end if;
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

-- ---------------------------------------------------------------- preparação
insert into auth.users values
  ('00000000-0000-0000-0000-0000000000f1', '{"business_name":"Pag A"}'),
  ('00000000-0000-0000-0000-0000000000f2', '{"business_name":"Pag B"}'),
  ('00000000-0000-0000-0000-0000000000f3', '{"business_name":"Pag R"}'),
  ('00000000-0000-0000-0000-0000000000f4', '{"business_name":"Pag S"}'),
  ('00000000-0000-0000-0000-0000000000f5', '{"business_name":"Pag Stripe"}'),
  ('00000000-0000-0000-0000-0000000000f6', '{"business_name":"Pag U"}'),
  ('00000000-0000-0000-0000-0000000000f7', '{"business_name":"Pag M"}'),
  ('00000000-0000-0000-0000-0000000000f8', '{"business_name":"Pag L"}'),
  ('00000000-0000-0000-0000-0000000000f9', '{"business_name":"Pag D28"}'),
  ('00000000-0000-0000-0000-0000000000fa', '{"business_name":"Pag D29"}'),
  ('00000000-0000-0000-0000-0000000000fb', '{"business_name":"Pag D30"}'),
  ('00000000-0000-0000-0000-0000000000fc', '{"business_name":"Pag G"}'),
  ('00000000-0000-0000-0000-0000000000fd', '{"business_name":"Pag Z1"}'),
  ('00000000-0000-0000-0000-0000000000fe', '{"business_name":"Pag Z2"}'),
  ('00000000-0000-0000-0000-0000000000ff', '{"business_name":"Pag Z3"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente', '+55219500' || (ascii(right(name, 1)))::text || '00', now(), 'manual' from businesses where name like 'Pag %';
create temp table pmsg (biz text, n int, id uuid);
do $$
declare b record; i int; ap uuid; mid uuid;
begin
  for b in select bz.id, right(bz.name, 1) as tag, c.id as customer_id from businesses bz join customers c on c.business_id = bz.id
            where bz.name in ('Pag A', 'Pag R', 'Pag S') loop
    for i in 1..4 loop
      insert into appointments (business_id, customer_id, served_at) values (b.id, b.customer_id, now()) returning id into ap;
      insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
        values (b.id, ap, b.customer_id, now(), 'PG' || b.tag || lpad(i::text, 5, '0')) returning id into mid;
      insert into pmsg values (b.tag, i, mid);
    end loop;
  end loop;
end $$;
grant select on pmsg to service_role;

create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Pag ' || $1 $$;
create function pg_temp.msg(tag text, n int) returns uuid language sql stable as $$ select id from pmsg where biz = $1 and pmsg.n = $2 $$;
-- Datas civis (America/Sao_Paulo), como o provedor informa os vencimentos
create function pg_temp.today() returns date language sql stable as $$ select (now() at time zone 'America/Sao_Paulo')::date $$;
create function pg_temp.c1() returns date language sql stable as $$ select pg_temp.today() - 10 $$;
create function pg_temp.m(d date, k int) returns date language sql immutable as $$ select (d + make_interval(months => k))::date $$;
create function pg_temp.ts(d date) returns timestamptz language sql immutable as $$ select d::timestamp at time zone 'America/Sao_Paulo' $$;
-- Evento normalizado como o webhook (C3) vai chamar
-- pdue/pnext: vencimento desta cobrança e da próxima (sem pnext: um mês depois, só para casos simples)
create function pg_temp.ev(tag text, event text, pid text, kind text, plan text, amount int,
                           credits int default null, pdue date default null, subid text default 'sub_A',
                           provider text default 'asaas', pnext date default null) returns text
  language sql as $$
  select apply_payment_event(provider, event, pid, pg_temp.biz(tag), kind::payment_kind_t, plan::plan_t, amount, credits,
                             pdue, case when pdue is null then null else coalesce(pnext, pg_temp.m(pdue, 1)) end,
                             case when kind = 'subscription' then subid end, now())
$$;
create function pg_temp.cycles(tag text) returns int language sql stable as $$
  select count(*)::int from credit_grants where business_id = pg_temp.biz(tag) and source = 'plan_cycle' $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$
  select * from subscriptions where business_id = pg_temp.biz(tag) $$;
create function pg_temp.paystatus(pid text) returns text language sql stable as $$
  select status::text from payments where provider_payment_id = pid $$;

-- ---------------------------------------------------------------- catálogo central
select pg_temp.check('plan_credits: essencial 20, profissional 50, trial 10, antigos sem cota',
  plan_credits('essencial') = 20 and plan_credits('profissional') = 50 and plan_credits('trial') = 10
  and plan_credits('monthly') is null and plan_credits('annual') is null);
select pg_temp.check('plan_offer: preços e pacotes; plano antigo não é vendável',
  (select row(credits, price_cents, pack_credits, pack_price_cents)::text from plan_offer('essencial')) = '(20,2990,5,800)'
  and (select row(credits, price_cents, pack_credits, pack_price_cents)::text from plan_offer('profissional')) = '(50,5990,10,1000)'
  and not exists (select 1 from plan_offer('annual')) and not exists (select 1 from plan_offer('monthly')));
select pg_temp.check('trial do signup usa plan_credits',
  (select quantity from credit_grants where business_id = pg_temp.biz('A') and source = 'trial') = 10);

-- ---------------------------------------------------------------- provedor padrão
select pg_temp.check('billing_provider: padrão asaas para novas assinaturas',
  (select pg_get_expr(d.adbin, d.adrelid) from pg_attrdef d join pg_attribute a on a.attrelid = d.adrelid and a.attnum = d.adnum
    where d.adrelid = 'subscriptions'::regclass and a.attname = 'billing_provider') = '''asaas''::text'
  and (pg_temp.sub('A')).billing_provider = 'asaas');
-- registro histórico de outro provedor (vinculado) é preservado e não aceita evento do Asaas
update subscriptions set billing_provider = 'stripe', provider_customer_id = 'cus_stripe_1', provider_subscription_id = 'sub_stripe_1'
 where business_id = pg_temp.biz('Stripe');
-- Plano escolhido ao assinar: registrado antes em pending_plan (C4)
update subscriptions set pending_plan = 'essencial' where business_id in (pg_temp.biz('A'), pg_temp.biz('R'), pg_temp.biz('S'));
update subscriptions set pending_plan = 'profissional' where business_id = pg_temp.biz('B');
update subscriptions set pending_plan = 'essencial'
 where business_id in (select id from businesses where name in ('Pag U', 'Pag M', 'Pag L', 'Pag D28', 'Pag D29', 'Pag D30', 'Pag G', 'Pag Z1', 'Pag Z2', 'Pag Z3'));

set role service_role;

-- ---------------------------------------------------------------- validações (nada é gravado)
create temp table counts as select (select count(*) from payments) as payments, (select count(*) from credit_grants) as grants;
select pg_temp.check('rejeita negócio desconhecido',
  apply_payment_event('asaas', 'confirmed', 'pay_x', gen_random_uuid(), 'subscription', 'essencial', 2990, null,
                      pg_temp.c1(), pg_temp.m(pg_temp.c1(), 1), 'sub_A', now()) = 'rejected_unknown_business');
select pg_temp.check('rejeita plano antigo', pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'annual', 25000, null, pg_temp.c1()) = 'rejected_plan');
select pg_temp.check('rejeita valor fora do catálogo', pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'essencial', 2900, null, pg_temp.c1()) = 'rejected_amount');
select pg_temp.check('rejeita assinatura com créditos avulsos', pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'essencial', 2990, 20, pg_temp.c1()) = 'rejected_credits');
select pg_temp.check('rejeita próximo vencimento a dois meses, no mesmo mês ou antes',
  pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'essencial', 2990, null, pg_temp.c1(), 'sub_A', 'asaas', pg_temp.m(pg_temp.c1(), 2)) = 'rejected_period'
  and pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'essencial', 2990, null, '2027-03-01', 'sub_A', 'asaas', '2027-03-31') = 'rejected_period'
  and pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'essencial', 2990, null, '2027-03-10', 'sub_A', 'asaas', '2027-03-05') = 'rejected_period');
select pg_temp.check('rejeita assinatura sem id do provedor', pg_temp.ev('A', 'confirmed', 'pay_x', 'subscription', 'essencial', 2990, null, pg_temp.c1(), null) = 'rejected_subscription');
select pg_temp.check('rejeita pacote com quantidade ou valor errados',
  pg_temp.ev('A', 'confirmed', 'pay_x', 'pack', 'essencial', 800, 10) = 'rejected_amount'
  and pg_temp.ev('A', 'confirmed', 'pay_x', 'pack', 'profissional', 800, 5) = 'rejected_amount');
select pg_temp.check('rejeita pacote com ciclo', pg_temp.ev('A', 'confirmed', 'pay_x', 'pack', 'essencial', 800, 5, pg_temp.c1()) = 'rejected_period');
select pg_temp.check('rejeita evento de outro provedor em assinatura já vinculada',
  pg_temp.ev('Stripe', 'confirmed', 'pay_x', 'subscription', 'essencial', 2990, null, pg_temp.c1(), 'sub_X') = 'rejected_provider'
  and (pg_temp.sub('Stripe')).billing_provider = 'stripe');
select pg_temp.expect_error('evento desconhecido', $q$select pg_temp.ev('A', 'paid', 'pay_x', 'pack', 'essencial', 800, 5)$q$, '22023');
select pg_temp.check('rejeições não gravam nada',
  (select count(*) from payments) = (select payments from counts) and (select count(*) from credit_grants) = (select grants from counts));

-- Cada evento e sua verificação ficam em instruções separadas: subconsultas usam o snapshot do início da
-- instrução e não enxergariam o efeito de um evento chamado na mesma instrução.
-- ---------------------------------------------------------------- Essencial e Profissional
select pg_temp.check('Essencial confirmado: applied', pg_temp.ev('A', 'confirmed', 'pay_A1', 'subscription', 'essencial', 2990, null, pg_temp.c1()) = 'applied');
select pg_temp.check('cota Essencial: 20 créditos válidos só no ciclo pago',
  exists (select 1 from credit_grants g join payments p on p.id = g.payment_id
           where p.provider_payment_id = 'pay_A1' and g.source = 'plan_cycle' and g.quantity = 20 and g.remaining = 20
             and g.period_start = pg_temp.ts(pg_temp.c1()) and g.valid_from = pg_temp.ts(pg_temp.c1()) and g.expires_at = pg_temp.ts(pg_temp.m(pg_temp.c1(), 1))));
select pg_temp.check('assinatura ativa no ciclo pago, vinculada ao provedor',
  (pg_temp.sub('A')).status = 'active' and (pg_temp.sub('A')).plan = 'essencial'
  and (pg_temp.sub('A')).current_period_start = pg_temp.ts(pg_temp.c1()) and (pg_temp.sub('A')).provider_subscription_id = 'sub_A'
  and (pg_temp.sub('A')).billing_provider = 'asaas' and pg_temp.paystatus('pay_A1') = 'paid');
select pg_temp.check('Profissional confirmado: applied',
  pg_temp.ev('B', 'confirmed', 'pay_B1', 'subscription', 'profissional', 5990, null, pg_temp.c1(), 'sub_B') = 'applied');
select pg_temp.check('cota Profissional: 50 créditos',
  (select quantity from credit_grants where business_id = pg_temp.biz('B') and source = 'plan_cycle') = 50
  and (pg_temp.sub('B')).plan = 'profissional');

-- ---------------------------------------------------------------- duplicidade
select pg_temp.check('evento repetido: duplicate',
  pg_temp.ev('A', 'confirmed', 'pay_A1', 'subscription', 'essencial', 2990, null, pg_temp.c1()) = 'duplicate');
select pg_temp.check('evento repetido: sem nova concessão', pg_temp.cycles('A') = 1);
select pg_temp.check('outro pagamento para o mesmo ciclo: reconcile_duplicate_cycle',
  pg_temp.ev('A', 'confirmed', 'pay_A1_dup', 'subscription', 'essencial', 2990, null, pg_temp.c1()) = 'reconcile_duplicate_cycle');
select pg_temp.check('outro pagamento para o mesmo ciclo: registrado como pago, sem segunda cota',
  pg_temp.cycles('A') = 1 and pg_temp.paystatus('pay_A1_dup') = 'paid');
select pg_temp.check('mesmo pagamento com outro ciclo: rejected_mismatch',
  pg_temp.ev('A', 'confirmed', 'pay_A1', 'subscription', 'essencial', 2990, null, pg_temp.m(pg_temp.c1(), 1)) = 'rejected_mismatch');
select pg_temp.check('mesmo pagamento com outro ciclo: nada muda',
  (select period_start from payments where provider_payment_id = 'pay_A1') = pg_temp.ts(pg_temp.c1()) and pg_temp.cycles('A') = 1);
select pg_temp.check('assinatura com id diferente do vinculado: rejected_subscription',
  pg_temp.ev('A', 'confirmed', 'pay_A9', 'subscription', 'essencial', 2990, null, pg_temp.m(pg_temp.c1(), 1), 'sub_OUTRA') = 'rejected_subscription');

-- ---------------------------------------------------------------- renovação e ciclos diferentes
select pg_temp.check('renovação: applied',
  pg_temp.ev('A', 'confirmed', 'pay_A2', 'subscription', 'essencial', 2990, null, pg_temp.m(pg_temp.c1(), 1)) = 'applied');
select pg_temp.check('renovação: cota própria do ciclo seguinte, válida só a partir do início dele',
  pg_temp.cycles('A') = 2
  and (select valid_from from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_A2') = pg_temp.ts(pg_temp.m(pg_temp.c1(), 1))
  and (select expires_at from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_A1') = pg_temp.ts(pg_temp.m(pg_temp.c1(), 1))
  and (pg_temp.sub('A')).current_period_start = pg_temp.ts(pg_temp.m(pg_temp.c1(), 1)));
select pg_temp.check('evento atrasado de ciclo anterior: ignored_stale',
  pg_temp.ev('A', 'overdue', 'pay_A1', 'subscription', 'essencial', 2990, null, pg_temp.c1()) = 'ignored_stale');
select pg_temp.check('evento atrasado não regride o ciclo vigente',
  (pg_temp.sub('A')).status = 'active' and (pg_temp.sub('A')).current_period_start = pg_temp.ts(pg_temp.m(pg_temp.c1(), 1)));

-- ---------------------------------------------------------------- pacote
select pg_temp.check('pacote confirmado: applied', pg_temp.ev('A', 'confirmed', 'pay_P1', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('pacote: 5 créditos por 30 dias',
  exists (select 1 from credit_grants g join payments p on p.id = g.payment_id
           where p.provider_payment_id = 'pay_P1' and g.source = 'pack' and g.quantity = 5
             and g.expires_at = g.valid_from + interval '30 days'));
select pg_temp.check('pacote repetido: duplicate', pg_temp.ev('A', 'confirmed', 'pay_P1', 'pack', 'essencial', 800, 5) = 'duplicate');
select pg_temp.check('pacote repetido: uma concessão',
  (select count(*) from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P1') = 1);

-- ---------------------------------------------------------------- fora de ordem
select pg_temp.check('estorno antes da confirmação: reconcile_refund_without_confirmation',
  pg_temp.ev('A', 'refunded', 'pay_P2', 'pack', 'essencial', 800, 5) = 'reconcile_refund_without_confirmation');
select pg_temp.check('estorno antes da confirmação: registrado', pg_temp.paystatus('pay_P2') = 'refunded');
select pg_temp.check('confirmação depois do estorno: ignored_stale',
  pg_temp.ev('A', 'confirmed', 'pay_P2', 'pack', 'essencial', 800, 5) = 'ignored_stale');
select pg_temp.check('confirmação depois do estorno: sem créditos',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P2'));
select pg_temp.check('vencido depois de pago: ignored_stale', pg_temp.ev('A', 'overdue', 'pay_P1', 'pack', 'essencial', 800, 5) = 'ignored_stale');
select pg_temp.check('removido depois de pago: reconcile', pg_temp.ev('A', 'canceled', 'pay_P1', 'pack', 'essencial', 800, 5) = 'reconcile_paid_payment_canceled');
select pg_temp.check('pago continua pago', pg_temp.paystatus('pay_P1') = 'paid');
select pg_temp.check('vencido: applied', pg_temp.ev('A', 'overdue', 'pay_P3', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('vencido: status overdue', pg_temp.paystatus('pay_P3') = 'overdue');
select pg_temp.check('pago depois de vencido: applied', pg_temp.ev('A', 'confirmed', 'pay_P3', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('pago depois de vencido: status paid', pg_temp.paystatus('pay_P3') = 'paid');
select pg_temp.check('removido antes de pagar: applied', pg_temp.ev('A', 'canceled', 'pay_P4', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('removido não volta a pago', pg_temp.ev('A', 'confirmed', 'pay_P4', 'pack', 'essencial', 800, 5) = 'ignored_stale');
select pg_temp.check('removido: sem créditos e status canceled',
  pg_temp.paystatus('pay_P4') = 'canceled'
  and not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P4'));

-- ---------------------------------------------------------------- reembolso após consumo
-- parcial: 2 de 5 consumidos
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select g.business_id, g.id, 'consume', -2, pg_temp.msg('A', 1)
    from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P1';
select pg_temp.check('reembolso após consumo parcial: applied', pg_temp.ev('A', 'refunded', 'pay_P1', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('reembolso após consumo parcial: revoga só o restante (3)',
  (select g.remaining from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P1') = 0
  and (select l.amount from credit_ledger l join credit_grants g on g.id = l.grant_id join payments p on p.id = g.payment_id
        where p.provider_payment_id = 'pay_P1' and l.entry_type = 'revoke') = -3
  and pg_temp.paystatus('pay_P1') = 'refunded');
-- E12v.2: consumo em concessão revogada fecha com compensação única
select pg_temp.check('crédito consumido compensa uma vez, origem segue zerada',
  release_credit(pg_temp.msg('A', 1)) = 'compensated'
  and (select g.remaining from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P1') = 0);
select pg_temp.check('compensação repetida é none', release_credit(pg_temp.msg('A', 1)) = 'none');
-- total: 5 de 5 consumidos → revogação 0 encerra a concessão
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select g.business_id, g.id, 'consume', -5, pg_temp.msg('A', 2)
    from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P3';
select pg_temp.check('reembolso após consumo total: applied', pg_temp.ev('A', 'refunded', 'pay_P3', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('reembolso após consumo total: revogação 0 encerra a concessão',
  (select l.amount from credit_ledger l join credit_grants g on g.id = l.grant_id join payments p on p.id = g.payment_id
    where p.provider_payment_id = 'pay_P3' and l.entry_type = 'revoke') = 0);
select pg_temp.check('compensação não reabre concessão revogada',
  release_credit(pg_temp.msg('A', 2)) = 'compensated');
select pg_temp.check('compensação total repetida é none', release_credit(pg_temp.msg('A', 2)) = 'none');
select pg_temp.check('concessão revogada continua com saldo 0',
  (select g.remaining from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_P3') = 0);
select pg_temp.check('reembolso repetido: duplicate', pg_temp.ev('A', 'refunded', 'pay_P3', 'pack', 'essencial', 800, 5) = 'duplicate');

-- ---------------------------------------------------------------- inadimplência e tolerância (R: dentro; S: vencida)
select pg_temp.check('R: ciclo 1 pago (já terminou)',
  pg_temp.ev('R', 'confirmed', 'pay_R1', 'subscription', 'essencial', 2990, null, pg_temp.m(pg_temp.today() - 5, -1), 'sub_R', 'asaas', pg_temp.today() - 5) = 'applied');
select pg_temp.check('R: pacote para enviar durante a tolerância', pg_temp.ev('R', 'confirmed', 'pay_RP', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('R: renovação vencida: applied',
  pg_temp.ev('R', 'overdue', 'pay_R2', 'subscription', 'essencial', 2990, null, pg_temp.today() - 5, 'sub_R') = 'applied');
select pg_temp.check('R: past_due com tolerância de 7 dias a partir do vencimento, sem cota nova',
  (pg_temp.sub('R')).status = 'past_due'
  and (pg_temp.sub('R')).grace_until = pg_temp.ts(pg_temp.today() + 2)
  and pg_temp.cycles('R') = 1);
select pg_temp.check('R: dentro da tolerância reserva com o saldo existente', reserve_credit(pg_temp.msg('R', 1)) = 'reserved');
select pg_temp.check('R: vencido repetido: duplicate',
  pg_temp.ev('R', 'overdue', 'pay_R2', 'subscription', 'essencial', 2990, null, pg_temp.today() - 5, 'sub_R') = 'duplicate');
select pg_temp.check('R: tolerância mantida', (pg_temp.sub('R')).grace_until = pg_temp.ts(pg_temp.today() + 2));
select pg_temp.check('R: pagamento do ciclo vencido: applied',
  pg_temp.ev('R', 'confirmed', 'pay_R2', 'subscription', 'essencial', 2990, null, pg_temp.today() - 5, 'sub_R') = 'applied');
select pg_temp.check('R: reativa, limpa a tolerância e concede a cota daquele ciclo',
  (pg_temp.sub('R')).status = 'active' and (pg_temp.sub('R')).grace_until is null and pg_temp.cycles('R') = 2);

select pg_temp.check('S: ciclo 1 pago',
  pg_temp.ev('S', 'confirmed', 'pay_S1', 'subscription', 'essencial', 2990, null, pg_temp.m(pg_temp.today() - 15, -1), 'sub_S', 'asaas', pg_temp.today() - 15) = 'applied');
select pg_temp.check('S: pacote', pg_temp.ev('S', 'confirmed', 'pay_SP', 'pack', 'essencial', 800, 5) = 'applied');
select pg_temp.check('S: renovação vencida há 15 dias: applied',
  pg_temp.ev('S', 'overdue', 'pay_S2', 'subscription', 'essencial', 2990, null, pg_temp.today() - 15, 'sub_S') = 'applied');
select pg_temp.check('S: tolerância já expirada', (pg_temp.sub('S')).status = 'past_due' and (pg_temp.sub('S')).grace_until < now());
-- C4a: após a tolerância a franquia fica bloqueada; o pacote vale pela própria validade (qualquer status).
select pg_temp.check('S: após a tolerância só o pacote conta no saldo', available_credits(pg_temp.biz('S')) = 5);
select pg_temp.check('S: após a tolerância reserva do pacote',
  reserve_credit(pg_temp.msg('S', 1)) = 'reserved'
  and (select g.source from credit_ledger l join credit_grants g on g.id = l.grant_id
        where l.message_id = pg_temp.msg('S', 1) and l.entry_type = 'consume') = 'pack');
reset role;
update subscriptions set grace_until = null where business_id = pg_temp.biz('S');
set role service_role;
select pg_temp.check('past_due sem grace_until: franquia bloqueada, só o pacote',
  available_credits(pg_temp.biz('S')) = 4 and reserve_credit(pg_temp.msg('S', 2)) = 'reserved');
reset role;

-- ---------------------------------------------------------------- plano inesperado
set role service_role;
select pg_temp.check('U: Essencial (pending_plan registrado): applied',
  pg_temp.ev('U', 'confirmed', 'pay_U1', 'subscription', 'essencial', 2990, null, '2027-05-10', 'sub_U', 'asaas', '2027-06-10') = 'applied');
select pg_temp.check('U: pending_plan limpo ao aplicar', (pg_temp.sub('U')).pending_plan is null and (pg_temp.sub('U')).plan = 'essencial');
select pg_temp.check('U: Profissional sem pending_plan: reconcile_unexpected_plan',
  pg_temp.ev('U', 'confirmed', 'pay_U2', 'subscription', 'profissional', 5990, null, '2027-06-10', 'sub_U', 'asaas', '2027-07-10') = 'reconcile_unexpected_plan');
select pg_temp.check('U: plano inesperado registra o pagamento, sem crédito e sem mudar a assinatura',
  pg_temp.paystatus('pay_U2') = 'paid' and pg_temp.cycles('U') = 1
  and (pg_temp.sub('U')).plan = 'essencial' and (pg_temp.sub('U')).current_period_start = pg_temp.ts('2027-05-10'));
select pg_temp.check('U: vencido de plano inesperado: reconcile, sem past_due',
  pg_temp.ev('U', 'overdue', 'pay_U3', 'subscription', 'profissional', 5990, null, '2027-07-10', 'sub_U', 'asaas', '2027-08-10') = 'reconcile_unexpected_plan');
select pg_temp.check('U: assinatura continua ativa', (pg_temp.sub('U')).status = 'active' and (pg_temp.sub('U')).grace_until is null);
reset role;
update subscriptions set pending_plan = 'profissional' where business_id = pg_temp.biz('U'); -- downgrade/upgrade autorizado (C4)
set role service_role;
select pg_temp.check('U: Profissional com pending_plan: applied',
  pg_temp.ev('U', 'confirmed', 'pay_U4', 'subscription', 'profissional', 5990, null, '2027-08-10', 'sub_U', 'asaas', '2027-09-10') = 'applied');
select pg_temp.check('U: cota do plano aplicado (50) e pending_plan limpo',
  (select g.quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_U4') = 50
  and (pg_temp.sub('U')).plan = 'profissional' and (pg_temp.sub('U')).pending_plan is null);
select pg_temp.check('U: pagamento atrasado do ciclo anterior (Essencial, plano antigo) não muda o plano',
  pg_temp.ev('U', 'confirmed', 'pay_U1', 'subscription', 'essencial', 2990, null, '2027-05-10', 'sub_U', 'asaas', '2027-06-10') = 'duplicate');
select pg_temp.check('U: plano segue Profissional', (pg_temp.sub('U')).plan = 'profissional');

-- ---------------------------------------------------------------- ciclos pelas datas reais de vencimento
create function pg_temp.grant_of(pid text) returns credit_grants language sql stable as $$
  select g.* from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = pid $$;
-- dia 31, ano comum: jan → fev (28) → mar (31) → abr (30)
select pg_temp.check('M: 31/01 → 28/02', pg_temp.ev('M', 'confirmed', 'pay_M1', 'subscription', 'essencial', 2990, null, '2027-01-31', 'sub_M', 'asaas', '2027-02-28') = 'applied');
select pg_temp.check('M: 28/02 → 31/03', pg_temp.ev('M', 'confirmed', 'pay_M2', 'subscription', 'essencial', 2990, null, '2027-02-28', 'sub_M', 'asaas', '2027-03-31') = 'applied');
select pg_temp.check('M: 31/03 → 30/04', pg_temp.ev('M', 'confirmed', 'pay_M3', 'subscription', 'essencial', 2990, null, '2027-03-31', 'sub_M', 'asaas', '2027-04-30') = 'applied');
select pg_temp.check('M: ciclos contíguos, meia-noite de São Paulo, fim exclusivo',
  (pg_temp.grant_of('pay_M1')).valid_from = '2027-01-31 00:00:00-03' and (pg_temp.grant_of('pay_M1')).expires_at = '2027-02-28 00:00:00-03'
  and (pg_temp.grant_of('pay_M2')).valid_from = (pg_temp.grant_of('pay_M1')).expires_at
  and (pg_temp.grant_of('pay_M3')).valid_from = (pg_temp.grant_of('pay_M2')).expires_at
  and (pg_temp.grant_of('pay_M3')).expires_at = '2027-04-30 00:00:00-03');
-- dia 31, ano bissexto
select pg_temp.check('L: 31/01/2028 → 29/02/2028', pg_temp.ev('L', 'confirmed', 'pay_L1', 'subscription', 'essencial', 2990, null, '2028-01-31', 'sub_L', 'asaas', '2028-02-29') = 'applied');
select pg_temp.check('L: 29/02/2028 → 31/03/2028', pg_temp.ev('L', 'confirmed', 'pay_L2', 'subscription', 'essencial', 2990, null, '2028-02-29', 'sub_L', 'asaas', '2028-03-31') = 'applied');
select pg_temp.check('L: fevereiro bissexto com 29 dias de cota',
  (pg_temp.grant_of('pay_L2')).valid_from = '2028-02-29 00:00:00-03' and (pg_temp.grant_of('pay_L1')).expires_at = (pg_temp.grant_of('pay_L2')).valid_from);
-- dias 28, 29 e 30 em janeiro → fevereiro de ano comum
select pg_temp.check('dia 28: 28/01 → 28/02', pg_temp.ev('D28', 'confirmed', 'pay_D28', 'subscription', 'essencial', 2990, null, '2027-01-28', 'sub_D28', 'asaas', '2027-02-28') = 'applied');
select pg_temp.check('dia 29: 29/01 → 28/02', pg_temp.ev('D29', 'confirmed', 'pay_D29', 'subscription', 'essencial', 2990, null, '2027-01-29', 'sub_D29', 'asaas', '2027-02-28') = 'applied');
select pg_temp.check('dia 30: 30/01 → 28/02', pg_temp.ev('D30', 'confirmed', 'pay_D30', 'subscription', 'essencial', 2990, null, '2027-01-30', 'sub_D30', 'asaas', '2027-02-28') = 'applied');
select pg_temp.check('dia 28 a 30: fim em 28/02 00:00 de São Paulo',
  (pg_temp.grant_of('pay_D28')).expires_at = '2027-02-28 00:00:00-03' and (pg_temp.grant_of('pay_D29')).expires_at = '2027-02-28 00:00:00-03'
  and (pg_temp.grant_of('pay_D30')).expires_at = '2027-02-28 00:00:00-03');
-- dia 30: fevereiro → março (próximo vencimento informado pelo provedor, não somado)
select pg_temp.check('dia 30: 28/02 → 30/03', pg_temp.ev('D30', 'confirmed', 'pay_D30b', 'subscription', 'essencial', 2990, null, '2027-02-28', 'sub_D30', 'asaas', '2027-03-30') = 'applied');
-- sobreposição e lacuna
select pg_temp.check('G: 10/01 → 10/02', pg_temp.ev('G', 'confirmed', 'pay_G1', 'subscription', 'essencial', 2990, null, '2027-01-10', 'sub_G', 'asaas', '2027-02-10') = 'applied');
select pg_temp.check('G: ciclo que começa dentro de outro: rejected_cycle_overlap',
  pg_temp.ev('G', 'confirmed', 'pay_G2', 'subscription', 'essencial', 2990, null, '2027-02-05', 'sub_G', 'asaas', '2027-03-05') = 'rejected_cycle_overlap');
select pg_temp.check('G: mesmo início com outro fim: rejected_cycle_overlap',
  pg_temp.ev('G', 'confirmed', 'pay_G3', 'subscription', 'essencial', 2990, null, '2027-01-10', 'sub_G', 'asaas', '2027-02-11') = 'rejected_cycle_overlap');
select pg_temp.check('G: lacuna menor que um mês (10/02 → 15/02): rejected_cycle_gap',
  pg_temp.ev('G', 'confirmed', 'pay_G4', 'subscription', 'essencial', 2990, null, '2027-02-15', 'sub_G', 'asaas', '2027-03-15') = 'rejected_cycle_gap');
select pg_temp.check('G: ciclo que termina dentro do seguinte: rejected_cycle_overlap',
  pg_temp.ev('G', 'confirmed', 'pay_G5', 'subscription', 'essencial', 2990, null, '2026-12-15', 'sub_G', 'asaas', '2027-01-15') = 'rejected_cycle_overlap');
select pg_temp.check('G: ciclo anterior que deixa lacuna menor que um mês (fim 05/01 antes de 10/01): rejected_cycle_gap',
  pg_temp.ev('G', 'confirmed', 'pay_G6', 'subscription', 'essencial', 2990, null, '2026-12-05', 'sub_G', 'asaas', '2027-01-05') = 'rejected_cycle_gap');
select pg_temp.check('G: ciclo seguinte encadeado e ciclo pulado (evento ainda não recebido) são aceitos',
  pg_temp.ev('G', 'overdue', 'pay_G7', 'subscription', 'essencial', 2990, null, '2027-03-10', 'sub_G', 'asaas', '2027-04-10') = 'applied');
select pg_temp.check('G: o ciclo que faltava encaixa exatamente entre os vizinhos',
  pg_temp.ev('G', 'confirmed', 'pay_G8', 'subscription', 'essencial', 2990, null, '2027-02-10', 'sub_G', 'asaas', '2027-03-10') = 'applied');
select pg_temp.check('G: rejeições não gravaram pagamentos',
  not exists (select 1 from payments where provider_payment_id in ('pay_G2', 'pay_G3', 'pay_G4', 'pay_G5', 'pay_G6')));
reset role;

-- ---------------------------------------------------------------- timezone da sessão não muda o ciclo
set role service_role;
set timezone = 'UTC';
select pg_temp.check('Z1 (sessão UTC)', pg_temp.ev('Z1', 'confirmed', 'pay_Z1', 'subscription', 'essencial', 2990, null, '2027-01-31', 'sub_Z1', 'asaas', '2027-02-28') = 'applied');
set timezone = 'Asia/Tokyo';
select pg_temp.check('Z2 (sessão Tóquio)', pg_temp.ev('Z2', 'confirmed', 'pay_Z2', 'subscription', 'essencial', 2990, null, '2027-01-31', 'sub_Z2', 'asaas', '2027-02-28') = 'applied');
set timezone = 'America/Sao_Paulo';
select pg_temp.check('Z3 (sessão São Paulo)', pg_temp.ev('Z3', 'confirmed', 'pay_Z3', 'subscription', 'essencial', 2990, null, '2027-01-31', 'sub_Z3', 'asaas', '2027-02-28') = 'applied');
select pg_temp.check('mesmo ciclo nos três fusos de sessão (instantes idênticos)',
  (select count(distinct (p.period_start, p.period_end)) from payments p where p.provider_payment_id in ('pay_Z1', 'pay_Z2', 'pay_Z3')) = 1
  and (select count(distinct (g.valid_from, g.expires_at)) from credit_grants g join payments p on p.id = g.payment_id
        where p.provider_payment_id in ('pay_Z1', 'pay_Z2', 'pay_Z3')) = 1
  and (select period_start from payments where provider_payment_id = 'pay_Z1') = '2027-01-31 03:00:00+00');
reset timezone;
set timezone = 'UTC';
select pg_temp.check('tolerância calculada igual em sessão UTC (Z1: vencido 28/02 → 07/03 00:00 de São Paulo)',
  pg_temp.ev('Z1', 'overdue', 'pay_Z1b', 'subscription', 'essencial', 2990, null, '2027-02-28', 'sub_Z1', 'asaas', '2027-03-31') = 'applied');
select pg_temp.check('Z1: grace_until = 2027-03-07 03:00 UTC', (pg_temp.sub('Z1')).grace_until = '2027-03-07 03:00:00+00');
reset timezone;
reset role;

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000f1';
select pg_temp.expect_error('dono chama apply_payment_event',
  $q$select apply_payment_event('asaas', 'confirmed', 'pay_hack', my_business_id(), 'pack', 'essencial', 800, 5)$q$, '42501');
select pg_temp.expect_error('dono chama plan_credits', $q$select plan_credits('essencial')$q$, '42501');
select pg_temp.expect_error('dono altera grace_until', $q$update subscriptions set grace_until = now() + interval '1 year'$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon chama apply_payment_event',
  $q$select apply_payment_event('asaas', 'confirmed', 'pay_hack', gen_random_uuid(), 'pack', 'essencial', 800, 5)$q$, '42501');
reset role;
select pg_temp.check('somente service_role executa as funções financeiras',
  has_function_privilege('service_role', 'apply_payment_event(text,text,text,uuid,payment_kind_t,plan_t,int,int,date,date,text,timestamptz)', 'execute')
  and not has_function_privilege('authenticated', 'apply_payment_event(text,text,text,uuid,payment_kind_t,plan_t,int,int,date,date,text,timestamptz)', 'execute')
  and not has_function_privilege('anon', 'plan_offer(plan_t)', 'execute'));

-- ---------------------------------------------------------------- invariantes
select pg_temp.check('nenhum pagamento com mais de uma concessão; nenhum ciclo com duas cotas',
  not exists (select payment_id from credit_grants where payment_id is not null group by payment_id having count(*) > 1)
  and not exists (select business_id, period_start from credit_grants where source = 'plan_cycle' group by 1, 2 having count(*) > 1));
select pg_temp.check('concessão paga sempre ligada a pagamento pago ou estornado',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.status not in ('paid', 'refunded')));
-- E12v.2: 'compensate' fecha consumo sem alterar remaining da origem
select pg_temp.check('remaining confere com o ledger',
  not exists (select 1 from credit_grants g where g.remaining <> (select coalesce(sum(l.amount), 0) from credit_ledger l where l.grant_id = g.id and l.entry_type <> 'compensate')));
