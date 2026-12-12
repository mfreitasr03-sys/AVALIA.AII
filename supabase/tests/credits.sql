-- Testes de créditos e pagamentos (PR A + PR B). Rodado por scripts/test-db.sh.
-- Cada verificação levanta exceção se o resultado não for o esperado.

create function pg_temp.expect_error(label text, stmt text, code text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FALHA: deveria falhar: %', label;
exception
  when others then
    if sqlstate <> code then raise exception 'FALHA: % (esperado %, veio % — %)', label, code, sqlstate, sqlerrm; end if;
    raise notice 'ok (recusado %): %', code, label;
end $$;

create function pg_temp.check(label text, ok boolean) returns void language plpgsql as $$
begin
  if not ok then raise exception 'FALHA: %', label; end if;
  raise notice 'ok: %', label;
end $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-0000000000d1', '{"business_name":"Cred A"}'),
  ('00000000-0000-0000-0000-0000000000d2', '{"business_name":"Cred B"}'),
  ('00000000-0000-0000-0000-0000000000d3', '{"business_name":"Cred C"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente ' || name, '+552190000' || (ascii(right(name, 1)) - 64)::text || '111', now(), 'manual'
  from businesses where name like 'Cred %';

-- Mensagens numeradas por negócio: msg('A', 1) ...
create temp table msgs (biz text, n int, id uuid);
do $$
declare b record; i int; ap uuid; mid uuid;
begin
  for b in select bz.id, right(bz.name, 1) as tag, c.id as customer_id from businesses bz join customers c on c.business_id = bz.id where bz.name like 'Cred %' loop
    for i in 1..8 loop
      insert into appointments (business_id, customer_id, served_at) values (b.id, b.customer_id, now()) returning id into ap;
      insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
        values (b.id, ap, b.customer_id, now(), 'CR' || b.tag || lpad(i::text, 5, '0')) returning id into mid;
      insert into msgs values (b.tag, i, mid);
    end loop;
  end loop;
end $$;
create function pg_temp.msg(biz text, n int) returns uuid language sql stable as $$ select id from msgs where msgs.biz = $1 and msgs.n = $2 $$;
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Cred ' || $1 $$;
create function pg_temp.grant_of(tag text, src text, qty int default null) returns uuid language sql stable as $$
  select id from credit_grants where business_id = pg_temp.biz($1) and source::text = $2 and ($3 is null or quantity = $3) $$;
create function pg_temp.rem(g uuid) returns int language sql stable as $$ select remaining from credit_grants where id = $1 $$;
grant select on msgs to service_role, authenticated;

-- ---------------------------------------------------------------- trial no signup
select pg_temp.check('signup cria trial de 10 créditos até trial_ends_at',
  (select count(*) from credit_grants g join subscriptions s on s.business_id = g.business_id
    where g.source = 'trial' and g.quantity = 10 and g.remaining = 10 and g.expires_at = s.trial_ends_at
      and g.business_id in (select id from businesses where name like 'Cred %')) = 3);
-- backfill idempotente: o mesmo insert da migração não cria nada de novo
insert into credit_grants (business_id, source, quantity, period_start, valid_from, expires_at)
select s.business_id, 'trial', 10, s.trial_ends_at - interval '7 days', s.trial_ends_at - interval '7 days', s.trial_ends_at
  from subscriptions s
 where s.status = 'trialing' and s.trial_ends_at > now()
   and not exists (select 1 from credit_grants g where g.business_id = s.business_id and g.source = 'trial');
select pg_temp.check('backfill de trial é idempotente', (select count(*) from credit_grants where source = 'trial') = (select count(*) from subscriptions));

-- ---------------------------------------------------------------- pagamentos e concessões (servidor)
set role service_role;
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, paid_at)
  values (pg_temp.biz('A'), 'asaas', 'pay_pack_1', 'pack', 'essencial', 5, 800, 'paid', now());
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents)
  values (pg_temp.biz('A'), 'asaas', 'pay_pack_2', 'pack', 'essencial', 5, 800);
select pg_temp.expect_error('pagamento repetido do provedor',
  $q$insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents) values (pg_temp.biz('A'), 'asaas', 'pay_pack_1', 'pack', 'essencial', 5, 800)$q$, '23505');
select pg_temp.expect_error('pacote sem quantidade',
  $q$insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents) values (pg_temp.biz('A'), 'asaas', 'pay_x', 'pack', 'essencial', 800)$q$, '23514');
select pg_temp.expect_error('assinatura sem ciclo',
  $q$insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents) values (pg_temp.biz('A'), 'asaas', 'pay_y', 'subscription', 'essencial', 2990)$q$, '23514');

insert into credit_grants (business_id, source, plan, payment_id, quantity, remaining, expires_at)
  values (pg_temp.biz('A'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_pack_1'), 5, 999, now() + interval '30 days');
select pg_temp.check('concessão nasce com saldo cheio e lançamento grant',
  pg_temp.rem(pg_temp.grant_of('A', 'pack')) = 5
  and (select count(*) from credit_ledger where grant_id = pg_temp.grant_of('A', 'pack') and entry_type = 'grant') = 1);
select pg_temp.expect_error('segunda concessão para o mesmo pagamento (webhook repetido)',
  $q$insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at) values (pg_temp.biz('A'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_pack_1'), 5, now() + interval '30 days')$q$, '23505');
select pg_temp.expect_error('concessão de outro negócio com pagamento de A',
  $q$insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at) values (pg_temp.biz('B'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_pack_2'), 5, now() + interval '30 days')$q$, '23503');
select pg_temp.expect_error('pacote sem pagamento',
  $q$insert into credit_grants (business_id, source, plan, quantity, expires_at) values (pg_temp.biz('A'), 'pack', 'essencial', 5, now() + interval '30 days')$q$, '23514');

insert into credit_grants (business_id, source, plan, quantity, period_start, expires_at)
  values (pg_temp.biz('A'), 'plan_cycle', 'essencial', 20, now() - interval '1 day', now() + interval '29 days');
select pg_temp.expect_error('cota duplicada no mesmo ciclo',
  $q$insert into credit_grants (business_id, source, plan, quantity, period_start, expires_at) select business_id, 'plan_cycle', 'essencial', 20, period_start, expires_at from credit_grants where id = pg_temp.grant_of('A', 'plan_cycle')$q$, '23505');
select pg_temp.expect_error('segundo trial',
  $q$insert into credit_grants (business_id, source, quantity, period_start, expires_at) values (pg_temp.biz('A'), 'trial', 10, now(), now() + interval '7 days')$q$, '23505');

-- ---------------------------------------------------------------- regras do ledger
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'consume', -1, pg_temp.msg('A', 1));
select pg_temp.check('consumo baixa o saldo da concessão usada', pg_temp.rem(pg_temp.grant_of('A', 'plan_cycle')) = 19);
select pg_temp.expect_error('segundo consumo em aberto da mesma mensagem (outra concessão)',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'pack'), 'consume', -1, pg_temp.msg('A', 1))$q$, '23514');
select pg_temp.expect_error('segundo consumo em aberto da mesma mensagem (mesma concessão)',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'consume', -1, pg_temp.msg('A', 1))$q$, '23514');
select pg_temp.expect_error('consumo sem mensagem',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'pack'), 'consume', -1)$q$, '23514');
select pg_temp.expect_error('consumo com mensagem de outro negócio',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'pack'), 'consume', -1, pg_temp.msg('B', 1))$q$, '23514');
select pg_temp.expect_error('lançamento em concessão de outro negócio',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('B'), pg_temp.grant_of('A', 'pack'), 'consume', -1, pg_temp.msg('B', 1))$q$, '23514');
select pg_temp.expect_error('saldo negativo',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'consume', -20, pg_temp.msg('A', 2))$q$, '23514');
select pg_temp.expect_error('sinal errado no consumo',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'consume', 1, pg_temp.msg('A', 2))$q$, '23514');

-- estorno: devolve, não passa do consumo, histórico preservado e permite novo consumo
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'refund', 1, pg_temp.msg('A', 1));
select pg_temp.check('estorno devolve o crédito', pg_temp.rem(pg_temp.grant_of('A', 'plan_cycle')) = 20);
select pg_temp.expect_error('segundo estorno da mesma mensagem',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'refund', 1, pg_temp.msg('A', 1))$q$, '23514');
select pg_temp.expect_error('estorno sem consumo naquela concessão',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'pack'), 'refund', 1, pg_temp.msg('A', 1))$q$, '23514');
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'plan_cycle'), 'consume', -1, pg_temp.msg('A', 1));
select pg_temp.check('mensagem estornada pode consumir de novo, com histórico completo',
  pg_temp.rem(pg_temp.grant_of('A', 'plan_cycle')) = 19
  and (select count(*) from credit_ledger where message_id = pg_temp.msg('A', 1)) = 3);

-- ---------------------------------------------------------------- validade e encerramento
insert into credit_grants (business_id, source, quantity, valid_from, expires_at) values
  (pg_temp.biz('A'), 'adjustment', 3, now() + interval '1 day', now() + interval '2 days'),   -- futura
  (pg_temp.biz('A'), 'adjustment', 4, now() - interval '2 days', now() - interval '1 day'),  -- vencida
  (pg_temp.biz('A'), 'adjustment', 5, now() - interval '1 day', now() + interval '30 days'), -- a expirar
  (pg_temp.biz('A'), 'adjustment', 6, now() - interval '1 day', now() + interval '30 days'), -- a revogar
  (pg_temp.biz('A'), 'adjustment', 7, now() - interval '1 day', now() + interval '30 days'); -- revogada sem uso
select pg_temp.expect_error('consumo antes do início da validade',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 3), 'consume', -1, pg_temp.msg('A', 2))$q$, '23514');
select pg_temp.expect_error('consumo depois do vencimento',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 4), 'consume', -1, pg_temp.msg('A', 2))$q$, '23514');

insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 5), 'consume', -2, pg_temp.msg('A', 2));
select pg_temp.expect_error('expiração parcial',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 5), 'expire', -1)$q$, '23514');
insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 5), 'expire', -3);
select pg_temp.check('expiração zera a concessão', pg_temp.rem(pg_temp.grant_of('A', 'adjustment', 5)) = 0);
select pg_temp.expect_error('estorno após expiração',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 5), 'refund', 1, pg_temp.msg('A', 2))$q$, '23514');
select pg_temp.expect_error('consumo após expiração',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 5), 'consume', -1, pg_temp.msg('A', 3))$q$, '23514');
select pg_temp.expect_error('revogação após expiração',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 5), 'revoke', 0)$q$, '23514');

insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 6), 'consume', -2, pg_temp.msg('A', 3));
select pg_temp.expect_error('revogação parcial',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 6), 'revoke', -2)$q$, '23514');
insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 6), 'revoke', -4);
select pg_temp.check('revogação zera a concessão', pg_temp.rem(pg_temp.grant_of('A', 'adjustment', 6)) = 0);
select pg_temp.expect_error('estorno após revogação',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 6), 'refund', 1, pg_temp.msg('A', 3))$q$, '23514');

insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 7), 'revoke', -7);
select pg_temp.expect_error('consumo após revogação',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 7), 'consume', -1, pg_temp.msg('A', 4))$q$, '23514');

-- ---------------------------------------------------------------- pendência: concessão toda consumida e depois revogada
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  values (pg_temp.biz('A'), 'adjustment', 1, now() - interval '1 day', now() + interval '30 days');
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 1), 'consume', -1, pg_temp.msg('A', 4));
select pg_temp.expect_error('revogação com valor diferente do saldo zero',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 1), 'revoke', -1)$q$, '23514');
insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 1), 'revoke', 0);
-- E12v.2: lost fecha o consumo e compensa uma vez (origem não ressuscita)
select pg_temp.check('release de concessão revogada compensa sem ressuscitar a origem',
  release_credit(pg_temp.msg('A', 4)) = 'compensated'
  and pg_temp.rem(pg_temp.grant_of('A', 'adjustment', 1)) = 0);
select pg_temp.check('par de compensação registrado e repetição é none',
  exists (select 1 from credit_compensations cc
           where cc.message_id = pg_temp.msg('A', 4)
             and cc.origin_grant_id = pg_temp.grant_of('A', 'adjustment', 1)));
select pg_temp.check('release repetido não compensa de novo',
  release_credit(pg_temp.msg('A', 4)) = 'none');
select pg_temp.expect_error('estorno direto em concessão revogada com saldo zero',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 1), 'refund', 1, pg_temp.msg('A', 4))$q$, '23514');

-- concessão que venceu (por data) depois do consumo: crédito não volta
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  values (pg_temp.biz('A'), 'adjustment', 2, now() - interval '1 day', now() + interval '30 days');
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 2), 'consume', -1, pg_temp.msg('A', 5));
reset role;
update credit_grants set expires_at = now() - interval '1 second' where id = pg_temp.grant_of('A', 'adjustment', 2); -- simula o vencimento
set role service_role;
select pg_temp.check('release de concessão vencida compensa sem ressuscitar a origem',
  release_credit(pg_temp.msg('A', 5)) = 'compensated'
  and pg_temp.rem(pg_temp.grant_of('A', 'adjustment', 2)) = 1);
select pg_temp.check('release vencido repetido é none',
  release_credit(pg_temp.msg('A', 5)) = 'none');
select pg_temp.expect_error('estorno direto em concessão vencida',
  $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) values (pg_temp.biz('A'), pg_temp.grant_of('A', 'adjustment', 2), 'refund', 1, pg_temp.msg('A', 5))$q$, '23514');

-- ---------------------------------------------------------------- reserve_credit / release_credit / available_credits (negócio C)
reset role;
update subscriptions set status = 'active', plan = 'essencial' where business_id = pg_temp.biz('C');
set role service_role;
insert into credit_ledger (business_id, grant_id, entry_type, amount) values (pg_temp.biz('C'), pg_temp.grant_of('C', 'trial'), 'revoke', -10);
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, paid_at) values
  (pg_temp.biz('C'), 'asaas', 'pay_c_late', 'pack', 'essencial', 5, 800, 'paid', now()),
  (pg_temp.biz('C'), 'asaas', 'pay_c_soon', 'pack', 'essencial', 5, 800, 'paid', now());
insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at) values
  (pg_temp.biz('C'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_c_late'), 1, now() + interval '25 days'),
  (pg_temp.biz('C'), 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_c_soon'), 1, now() + interval '10 days');
insert into credit_grants (business_id, source, plan, quantity, period_start, expires_at)
  values (pg_temp.biz('C'), 'plan_cycle', 'essencial', 2, now() - interval '1 day', now() + interval '29 days');
select pg_temp.check('available_credits soma só concessões utilizáveis', available_credits(pg_temp.biz('C')) = 4);

create temp table picks (n int, result text, grant_id uuid);
grant all on picks to service_role;
do $$ declare i int; r text; begin
  for i in 1..5 loop
    r := reserve_credit(pg_temp.msg('C', i));
    insert into picks select i, r, (select grant_id from credit_ledger where message_id = pg_temp.msg('C', i) and entry_type = 'consume');
  end loop;
end $$;
select pg_temp.check('reserva consome o ciclo antes dos pacotes, e pacotes por vencimento',
  (select array_agg(coalesce(g.source::text || coalesce('-' || p.provider_payment_id, ''), p2.result) order by p2.n)
     from picks p2 left join credit_grants g on g.id = p2.grant_id left join payments p on p.id = g.payment_id)
  = array['plan_cycle', 'plan_cycle', 'pack-pay_c_soon', 'pack-pay_c_late', 'no_credit']);
select pg_temp.check('saldo nunca negativo: sem crédito a reserva recusa', available_credits(pg_temp.biz('C')) = 0);
select pg_temp.check('reserva é idempotente',
  reserve_credit(pg_temp.msg('C', 1)) = 'already_reserved'
  and (select count(*) from credit_ledger where message_id = pg_temp.msg('C', 1) and entry_type = 'consume') = 1);
select pg_temp.check('release devolve só uma vez', release_credit(pg_temp.msg('C', 1)) = 'released' and release_credit(pg_temp.msg('C', 1)) = 'none');
select pg_temp.check('crédito devolvido volta a ser reservável', reserve_credit(pg_temp.msg('C', 5)) = 'reserved');
reset role;
update messages set is_test = true where id = pg_temp.msg('C', 6);
update subscriptions set status = 'expired' where business_id = pg_temp.biz('C');
set role service_role;
select pg_temp.check('mensagem de teste não consome', reserve_credit(pg_temp.msg('C', 6)) = 'test');
select pg_temp.check('assinatura inelegível não reserva', reserve_credit(pg_temp.msg('C', 7)) = 'ineligible');
reset role;
update subscriptions set status = 'trialing', trial_ends_at = now() - interval '1 minute' where business_id = pg_temp.biz('B');
set role service_role;
select pg_temp.check('trial vencido não reserva', reserve_credit(pg_temp.msg('B', 1)) = 'ineligible');

-- ---------------------------------------------------------------- imutabilidade
select pg_temp.expect_error('servidor altera lançamento', 'update credit_ledger set amount = 100', '42501');
select pg_temp.expect_error('servidor apaga lançamento', 'delete from credit_ledger', '42501');
select pg_temp.expect_error('servidor altera saldo direto', 'update credit_grants set remaining = 999', '42501');
reset role;

-- ---------------------------------------------------------------- dono: só lê o que é dele; sem acesso às funções
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000d2';
select pg_temp.check('RLS esconde créditos e pagamentos de outro negócio',
  (select count(*) from credit_grants where business_id <> pg_temp.biz('B')) = 0
  and (select count(*) from payments) = 0
  and (select count(*) from credit_ledger where business_id <> pg_temp.biz('B')) = 0);
select pg_temp.expect_error('dono cria concessão', $q$insert into credit_grants (business_id, source, quantity, expires_at) values (my_business_id(), 'adjustment', 999, now() + interval '1 day')$q$, '42501');
select pg_temp.expect_error('dono lança crédito', $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select business_id, id, 'refund', 1 from credit_grants limit 1$q$, '42501');
select pg_temp.expect_error('dono marca pagamento como pago', $q$update payments set status = 'paid'$q$, '42501');
select pg_temp.expect_error('dono reserva crédito', $q$select reserve_credit(gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono devolve crédito', $q$select release_credit(gen_random_uuid())$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon lê pagamentos', 'select 1 from payments', '42501');
reset role;

-- ---------------------------------------------------------------- planos antigos e ciclo
update subscriptions set plan = 'annual' where business_id = pg_temp.biz('A');
select pg_temp.expect_error('ciclo com fim antes do início',
  $q$update subscriptions set current_period_start = now(), current_period_end = now() - interval '1 day' where business_id = pg_temp.biz('A')$q$, '23514');

-- ---------------------------------------------------------------- invariante: remaining = soma do ledger
-- (E12v.2: 'compensate' fecha consumo sem alterar remaining da origem)
select pg_temp.check('remaining confere com o ledger em todas as concessões',
  not exists (select 1 from credit_grants g
               where g.remaining <> (select coalesce(sum(l.amount), 0) from credit_ledger l
                                      where l.grant_id = g.id and l.entry_type <> 'compensate'))
  and not exists (select 1 from credit_grants g
               where not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type = 'grant')));
select pg_temp.check('nenhuma mensagem com mais de um consumo em aberto',
  not exists (select message_id from (
                 select message_id, grant_id from credit_ledger
                  where entry_type in ('consume', 'refund', 'compensate') and message_id is not null
                  group by message_id, grant_id having -sum(amount) > 0) open_per_grant
               group by message_id having count(*) > 1));
