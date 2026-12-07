-- Testes de eventos tardios de assinaturas anteriores (C4f). Rodado por scripts/test-db.sh.
-- Chamada e conferência em comandos separados (um comando não vê o efeito da própria chamada).
create function pg_temp.check(label text, ok boolean) returns void language plpgsql as $$
begin
  if not coalesce(ok, false) then raise exception 'FALHA: %', label; end if;
  raise notice 'ok: %', label;
end $$;

-- ---------------------------------------------------------------- preparação
-- Negócio A: assinou essencial (sub_F1_OLD, hoje encerrada no histórico), depois reassiniu
-- profissional (sub_F1_NEW, vigente). Negócio B: vigente própria, para a prova cruzada.
insert into auth.users values
  ('00000000-0000-0000-0000-0000000004f1', '{"business_name":"C4f A"}'),
  ('00000000-0000-0000-0000-0000000004f2', '{"business_name":"C4f B"}');

create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'C4f ' || $1 $$;
create function pg_temp.ts(d date) returns timestamptz language sql immutable as $$ select d::timestamp at time zone 'America/Sao_Paulo' $$;
create function pg_temp.paystatus(pid text) returns text language sql stable as $$
  select status::text from payments where provider_payment_id = pid $$;
-- Estado da assinatura vigente em uma linha comparável (prova de "vigente intocada")
create function pg_temp.substate(tag text) returns text language sql stable as $$
  select status::text || '|' || plan::text || '|' || coalesce(provider_subscription_id, '-')
         || '|' || coalesce(current_period_start::text, '-') || '|' || coalesce(grace_until::text, '-')
    from subscriptions where business_id = pg_temp.biz($1) $$;
-- Evento normalizado como o processador (C3c) chama para a assinatura ANTERIOR do negócio A
create function pg_temp.ev_old(event text, pid text, plan text default 'essencial', amount int default 2990,
                               pdue date default null, pnext date default null) returns text
  language sql as $$
  select apply_payment_event('asaas', event, pid, pg_temp.biz('A'), 'subscription', plan::plan_t, amount, null,
                             pdue, pnext, 'sub_F1_OLD', now()) $$;

-- Vigente do negócio A: profissional ativa, ciclo 2027-03-10 → 2027-04-10
update subscriptions
   set status = 'active', plan = 'profissional', billing_provider = 'asaas',
       provider_customer_id = 'cus_F1', provider_subscription_id = 'sub_F1_NEW',
       current_period_start = pg_temp.ts('2027-03-10'), current_period_end = pg_temp.ts('2027-04-10'),
       grace_until = null
 where business_id = pg_temp.biz('A');
-- Vigente do negócio B
update subscriptions
   set status = 'active', plan = 'essencial', billing_provider = 'asaas',
       provider_customer_id = 'cus_F2', provider_subscription_id = 'sub_F2_CUR',
       current_period_start = pg_temp.ts('2027-03-10'), current_period_end = pg_temp.ts('2027-04-10')
 where business_id = pg_temp.biz('B');
-- Histórico do negócio A: a anterior (encerrada) e a vigente (ativa)
insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at, ended_at)
values (pg_temp.biz('A'), 'asaas', 'essencial', 'ended', 'cus_F1', 'sub_F1_OLD', pg_temp.ts('2026-11-10'), pg_temp.ts('2027-03-01')),
       (pg_temp.biz('A'), 'asaas', 'profissional', 'active', 'cus_F1', 'sub_F1_NEW', pg_temp.ts('2027-03-01'), null);

-- Pagamentos da assinatura ANTERIOR (registrados quando ela era a vigente)
insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, paid_at, period_start, period_end)
values (pg_temp.biz('A'), 'asaas', 'pay_F1_PAID', 'subscription', 'essencial', 2990, 'paid', pg_temp.ts('2027-01-12'),
        pg_temp.ts('2027-01-10'), pg_temp.ts('2027-02-10')),
       (pg_temp.biz('A'), 'asaas', 'pay_F1_PEND', 'subscription', 'essencial', 2990, 'pending', null,
        pg_temp.ts('2027-02-10'), pg_temp.ts('2027-03-10')),
       (pg_temp.biz('A'), 'asaas', 'pay_F1_PEND2', 'subscription', 'essencial', 2990, 'pending', null,
        pg_temp.ts('2026-12-10'), pg_temp.ts('2027-01-10')),
       (pg_temp.biz('A'), 'asaas', 'pay_F1_PEND3', 'subscription', 'essencial', 2990, 'pending', null,
        pg_temp.ts('2026-11-10'), pg_temp.ts('2026-12-10')),
       (pg_temp.biz('A'), 'asaas', 'pay_F1_PEND4', 'subscription', 'essencial', 2990, 'pending', null,
        pg_temp.ts('2026-10-10'), pg_temp.ts('2026-11-10'));
-- Cota do ciclo pago da assinatura anterior (20 créditos, saldo cheio)
insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
select pg_temp.biz('A'), 'plan_cycle', 'essencial', id, 20, pg_temp.ts('2027-01-10'), pg_temp.ts('2027-01-10'), pg_temp.ts('2027-02-10')
  from payments where provider_payment_id = 'pay_F1_PAID';

create temp table f1state (v text);
insert into f1state select pg_temp.substate('A');
create function pg_temp.substate_a0() returns text language sql stable as $$ select v from f1state $$;

-- ---------------------------------------------------------------- estorno tardio (pagamento existente e pago)
create temp table r (v text);
insert into r select pg_temp.ev_old('refunded', 'pay_F1_PAID', 'essencial', 2990, '2027-01-10', '2027-02-10');
select pg_temp.check('C4f: estorno tardio de pagamento da assinatura anterior é aplicado', (select v from r) = 'applied');
select pg_temp.check('C4f: pagamento estornado', pg_temp.paystatus('pay_F1_PAID') = 'refunded');
select pg_temp.check('C4f: saldo restante da concessão do pagamento é revogado',
  (select remaining from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_F1_PAID') = 0
  and exists (select 1 from credit_ledger l join credit_grants g on g.id = l.grant_id join payments p on p.id = g.payment_id
               where p.provider_payment_id = 'pay_F1_PAID' and l.entry_type = 'revoke' and l.amount = -20));
select pg_temp.check('C4f: estorno tardio não toca a assinatura vigente', pg_temp.substate('A') = pg_temp.substate_a0());
truncate r; insert into r select pg_temp.ev_old('refunded', 'pay_F1_PAID', 'essencial', 2990, '2027-01-10', '2027-02-10');
select pg_temp.check('C4f: estorno tardio repetido é duplicate', (select v from r) = 'duplicate');

-- ---------------------------------------------------------------- vencimento tardio (pagamento existente)
truncate r; insert into r select pg_temp.ev_old('overdue', 'pay_F1_PEND', 'essencial', 2990, '2027-02-10', '2027-03-10');
select pg_temp.check('C4f: vencimento tardio é aplicado ao pagamento', (select v from r) = 'applied');
select pg_temp.check('C4f: pagamento vencido', pg_temp.paystatus('pay_F1_PEND') = 'overdue');
select pg_temp.check('C4f: vencimento tardio NÃO põe a vigente em past_due nem cria grace_until',
  pg_temp.substate('A') = pg_temp.substate_a0());
truncate r; insert into r select pg_temp.ev_old('overdue', 'pay_F1_PEND', 'essencial', 2990, '2027-02-10', '2027-03-10');
select pg_temp.check('C4f: vencimento tardio repetido é duplicate', (select v from r) = 'duplicate');

-- ---------------------------------------------------------------- confirmação tardia de pagamento existente
truncate r; insert into r select pg_temp.ev_old('confirmed', 'pay_F1_PEND', 'essencial', 2990, '2027-02-10', '2027-03-10');
select pg_temp.check('C4f: confirmação tardia de pagamento existente vai para conciliação',
  (select v from r) = 'reconcile_historical_payment');
select pg_temp.check('C4f: o fato é registrado no pagamento (paid + paid_at)',
  pg_temp.paystatus('pay_F1_PEND') = 'paid'
  and (select paid_at is not null from payments where provider_payment_id = 'pay_F1_PEND'));
select pg_temp.check('C4f: confirmação tardia NÃO concede cota do ciclo antigo',
  not exists (select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_F1_PEND'));
select pg_temp.check('C4f: confirmação tardia não toca a vigente', pg_temp.substate('A') = pg_temp.substate_a0());

-- ---------------------------------------------------------------- pagamento desconhecido da assinatura anterior
truncate r; insert into r select pg_temp.ev_old('confirmed', 'pay_F1_LATE', 'essencial', 2990, '2027-02-10', '2027-03-10');
select pg_temp.check('C4f: pagamento desconhecido de assinatura anterior vai para conciliação',
  (select v from r) = 'reconcile_historical_payment');
select pg_temp.check('C4f: pagamento desconhecido NÃO é registrado',
  not exists (select 1 from payments where provider_payment_id = 'pay_F1_LATE'));
select pg_temp.check('C4f: pagamento desconhecido não toca a vigente', pg_temp.substate('A') = pg_temp.substate_a0());
truncate r; insert into r select pg_temp.ev_old('refunded', 'pay_F1_LATE_REF', 'essencial', 2990, '2027-02-10', '2027-03-10');
select pg_temp.check('C4f: estorno de pagamento desconhecido de assinatura anterior também é conciliação',
  (select v from r) = 'reconcile_historical_payment');
select pg_temp.check('C4f: estorno desconhecido NÃO é registrado',
  not exists (select 1 from payments where provider_payment_id = 'pay_F1_LATE_REF'));

-- ---------------------------------------------------------------- remoção tardia e estorno sem confirmação
truncate r; insert into r select pg_temp.ev_old('canceled', 'pay_F1_PEND2', 'essencial', 2990, '2026-12-10', '2027-01-10');
select pg_temp.check('C4f: remoção tardia de pagamento existente é aplicada', (select v from r) = 'applied');
select pg_temp.check('C4f: pagamento removido', pg_temp.paystatus('pay_F1_PEND2') = 'canceled');
truncate r; insert into r select pg_temp.ev_old('refunded', 'pay_F1_PEND3', 'essencial', 2990, '2026-11-10', '2026-12-10');
select pg_temp.check('C4f: estorno tardio sem confirmação prévia é reconcile_refund_without_confirmation',
  (select v from r) = 'reconcile_refund_without_confirmation');
select pg_temp.check('C4f: pagamento marcado refunded', pg_temp.paystatus('pay_F1_PEND3') = 'refunded');

-- ---------------------------------------------------------------- incoerência com o pagamento registrado
truncate r; insert into r select pg_temp.ev_old('confirmed', 'pay_F1_PEND4', 'profissional', 5990, '2026-10-10', '2026-11-10');
select pg_temp.check('C4f: plano/valor divergente do pagamento registrado é rejected_mismatch',
  (select v from r) = 'rejected_mismatch');
select pg_temp.check('C4f: pagamento divergente continua pending', pg_temp.paystatus('pay_F1_PEND4') = 'pending');

-- ---------------------------------------------------------------- regressões do caminho vigente
-- Assinatura fora da vigente e fora do histórico: continua rejected_subscription
truncate r;
insert into r select apply_payment_event('asaas', 'confirmed', 'pay_F1_GHOST', pg_temp.biz('A'), 'subscription',
                                         'essencial', 2990, null, '2027-03-10', '2027-04-10', 'sub_F1_GHOST', now());
select pg_temp.check('C4f: assinatura desconhecida continua rejected_subscription', (select v from r) = 'rejected_subscription');
select pg_temp.check('C4f: nada é registrado para assinatura desconhecida',
  not exists (select 1 from payments where provider_payment_id = 'pay_F1_GHOST'));
-- Histórico de OUTRO negócio não roteia: sub_F1_OLD é do negócio A, não do B
truncate r;
insert into r select apply_payment_event('asaas', 'refunded', 'pay_F2_X', pg_temp.biz('B'), 'subscription',
                                         'essencial', 2990, null, '2027-01-10', '2027-02-10', 'sub_F1_OLD', now());
select pg_temp.check('C4f: histórico de outro negócio não é aceito (rejected_subscription)',
  (select v from r) = 'rejected_subscription');
-- Evento da vigente segue o caminho de sempre: confirma, concede a cota do ciclo e mantém a vigente
truncate r;
insert into r select apply_payment_event('asaas', 'confirmed', 'pay_F1_NEW1', pg_temp.biz('A'), 'subscription',
                                         'profissional', 5990, null, '2027-03-10', '2027-04-10', 'sub_F1_NEW', now());
select pg_temp.check('C4f: evento da vigente continua applied', (select v from r) = 'applied');
select pg_temp.check('C4f: cota do ciclo vigente concedida (50 créditos)',
  (select quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_F1_NEW1') = 50);
select pg_temp.check('C4f: vigente continua ativa/profissional no mesmo ciclo',
  pg_temp.substate('A') = pg_temp.substate_a0());
