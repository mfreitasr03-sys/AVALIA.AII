-- Testes de integridade de créditos e pagamentos (PR A). Rodado por scripts/test-db.sh.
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

insert into auth.users values
  ('00000000-0000-0000-0000-0000000000d1', '{"business_name":"Cred A"}'),
  ('00000000-0000-0000-0000-0000000000d2', '{"business_name":"Cred B"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente ' || name, case name when 'Cred A' then '+5521900001111' else '+5521900002222' end, now(), 'manual'
  from businesses where name like 'Cred %';
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() from customers where business_id in (select id from businesses where name like 'Cred %');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
  select business_id, id, customer_id, now(), case when row_number() over () = 1 then 'CRED0001' else 'CRED0002' end
  from appointments where business_id in (select id from businesses where name like 'Cred %');

create temp table ids as
  select (select id from businesses where name = 'Cred A') as a,
         (select id from businesses where name = 'Cred B') as b,
         (select m.id from messages m join businesses b on b.id = m.business_id where b.name = 'Cred A') as msg_a,
         (select m.id from messages m join businesses b on b.id = m.business_id where b.name = 'Cred B') as msg_b;
grant select on ids to service_role, authenticated;

-- ---------------------------------------------------------------- service_role: fluxo normal
set role service_role;

insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, paid_at)
  select a, 'asaas', 'pay_pack_1', 'pack', 'essencial', 5, 800, 'paid', now() from ids;
insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents)
  select a, 'asaas', 'pay_pack_2', 'pack', 'essencial', 5, 800 from ids;

do $$ begin
  perform pg_temp.expect_error('pagamento repetido do provedor',
    $q$insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents) select a, 'asaas', 'pay_pack_1', 'pack', 'essencial', 5, 800 from ids$q$, '23505');
  perform pg_temp.expect_error('pacote sem quantidade',
    $q$insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents) select a, 'asaas', 'pay_x', 'pack', 'essencial', 800 from ids$q$, '23514');
  perform pg_temp.expect_error('assinatura sem ciclo',
    $q$insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents) select a, 'asaas', 'pay_y', 'subscription', 'essencial', 2990 from ids$q$, '23514');
end $$;

-- Concessão do pacote: nasce com saldo cheio e lançamento 'grant'
insert into credit_grants (business_id, source, plan, payment_id, quantity, remaining, expires_at)
  select a, 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_pack_1'), 5, 999, now() + interval '30 days' from ids;
do $$ begin
  if (select remaining from credit_grants where source = 'pack') <> 5 then raise exception 'FALHA: remaining deve nascer igual a quantity'; end if;
  if (select count(*) from credit_ledger where entry_type = 'grant') <> 1 then raise exception 'FALHA: concessão deve gerar lançamento grant'; end if;
  raise notice 'ok: concessão nasce com saldo cheio e lançamento grant';

  perform pg_temp.expect_error('segunda concessão para o mesmo pagamento (webhook repetido)',
    $q$insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at) select a, 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_pack_1'), 5, now() + interval '30 days' from ids$q$, '23505');
  perform pg_temp.expect_error('concessão de outro negócio com o pagamento de A',
    $q$insert into credit_grants (business_id, source, plan, payment_id, quantity, expires_at) select b, 'pack', 'essencial', (select id from payments where provider_payment_id = 'pay_pack_2'), 5, now() + interval '30 days' from ids$q$, '23503');
  perform pg_temp.expect_error('pacote sem pagamento',
    $q$insert into credit_grants (business_id, source, plan, quantity, expires_at) select a, 'pack', 'essencial', 5, now() + interval '30 days' from ids$q$, '23514');
end $$;

-- Ciclo e trial: um por ciclo / um por negócio
insert into credit_grants (business_id, source, plan, quantity, period_start, expires_at)
  select a, 'plan_cycle', 'essencial', 20, '2026-12-01', '2027-01-01' from ids; -- valid_from = now()
insert into credit_grants (business_id, source, quantity, period_start, valid_from, expires_at)
  select a, 'trial', 10, '2026-11-24', '2026-11-24', '2026-12-01' from ids;
do $$ begin
  perform pg_temp.expect_error('cota duplicada no mesmo ciclo',
    $q$insert into credit_grants (business_id, source, plan, quantity, period_start, expires_at) select a, 'plan_cycle', 'essencial', 20, '2026-12-01', '2027-01-01' from ids$q$, '23505');
  perform pg_temp.expect_error('segundo trial',
    $q$insert into credit_grants (business_id, source, quantity, period_start, valid_from, expires_at) select a, 'trial', 10, '2026-12-01', '2026-12-01', '2026-12-08' from ids$q$, '23505');
end $$;

-- Consumo em mais de uma concessão pela mesma mensagem, com rastreio
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select a, (select id from credit_grants where source = 'plan_cycle'), 'consume', -1, msg_a from ids;
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select a, (select id from credit_grants where source = 'pack'), 'consume', -1, msg_a from ids;
do $$ begin
  if (select remaining from credit_grants where source = 'plan_cycle') <> 19 or (select remaining from credit_grants where source = 'pack') <> 4 then
    raise exception 'FALHA: consumo deve baixar o saldo da concessão usada';
  end if;
  raise notice 'ok: mensagem consome de duas concessões, cada uma rastreada';

  perform pg_temp.expect_error('consumo duplicado da mesma mensagem na mesma concessão',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'pack'), 'consume', -1, msg_a from ids$q$, '23505');
  perform pg_temp.expect_error('consumo sem mensagem',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select a, (select id from credit_grants where source = 'pack'), 'consume', -1 from ids$q$, '23514');
  perform pg_temp.expect_error('consumo com mensagem de outro negócio',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'trial'), 'consume', -1, msg_b from ids$q$, '23514');
  perform pg_temp.expect_error('lançamento em concessão de outro negócio',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select b, (select id from credit_grants where source = 'trial'), 'consume', -1, msg_b from ids$q$, '23514');
  perform pg_temp.expect_error('saldo negativo',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'plan_cycle'), 'consume', -20, msg_a from ids$q$, '23514');
  perform pg_temp.expect_error('sinal errado no consumo',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'plan_cycle'), 'consume', 1, msg_a from ids$q$, '23514');
end $$;

-- Estorno limitado ao que a mensagem consumiu
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  select a, (select id from credit_grants where source = 'pack'), 'refund', 1, msg_a from ids;
do $$ begin
  if (select remaining from credit_grants where source = 'pack') <> 5 then raise exception 'FALHA: estorno deve devolver o crédito'; end if;
  perform pg_temp.expect_error('segundo estorno da mesma mensagem',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'pack'), 'refund', 1, msg_a from ids$q$, '23514');
  perform pg_temp.expect_error('estorno maior que o consumo',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'trial'), 'refund', 1, msg_a from ids$q$, '23514');
  raise notice 'ok: estorno devolve e não passa do consumo';
end $$;

-- Expiração zera o saldo restante; não repete
insert into credit_ledger (business_id, grant_id, entry_type, amount)
  select business_id, id, 'expire', -remaining from credit_grants where source = 'trial';
do $$ begin
  if (select remaining from credit_grants where source = 'trial') <> 0 then raise exception 'FALHA: expiração deve zerar o saldo'; end if;
  perform pg_temp.expect_error('expiração repetida',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select business_id, id, 'expire', -remaining from credit_grants where source = 'trial'$q$, '23514');
end $$;

-- Ledger e concessões são só inclusão
do $$ begin
  perform pg_temp.expect_error('servidor altera lançamento', 'update credit_ledger set amount = 100', '42501');
  perform pg_temp.expect_error('servidor apaga lançamento', 'delete from credit_ledger', '42501');
  perform pg_temp.expect_error('servidor altera saldo direto', 'update credit_grants set remaining = 999', '42501');
  raise notice 'ok: ledger e concessões só aceitam inclusão';
end $$;
reset role;

-- ---------------------------------------------------------------- dono: só lê o que é dele
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000d2';
do $$ begin
  if (select count(*) from credit_grants) <> 0 or (select count(*) from payments) <> 0 or (select count(*) from credit_ledger) <> 0 then
    raise exception 'FALHA: RLS deveria esconder créditos e pagamentos de outro negócio';
  end if;
end $$;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000d1';
do $$ begin
  if (select count(*) from credit_grants) <> 3 or (select count(*) from payments) <> 2 then
    raise exception 'FALHA: dono deveria ver as próprias concessões e pagamentos';
  end if;
  perform pg_temp.expect_error('dono cria concessão', $q$insert into credit_grants (business_id, source, quantity, expires_at) values (my_business_id(), 'adjustment', 999, now() + interval '1 day')$q$, '42501');
  perform pg_temp.expect_error('dono lança crédito', $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select business_id, id, 'refund', 1 from credit_grants limit 1$q$, '42501');
  perform pg_temp.expect_error('dono marca pagamento como pago', $q$update payments set status = 'paid'$q$, '42501');
  raise notice 'ok: dono só lê os próprios créditos e pagamentos';
end $$;
reset role;

-- ---------------------------------------------------------------- anon
set role anon;
do $$ begin
  perform pg_temp.expect_error('anon lê pagamentos', 'select 1 from payments', '42501');
end $$;
reset role;

-- Plano antigo continua válido no histórico; novos planos aceitos
update subscriptions set plan = 'annual' where business_id = (select a from ids);
update subscriptions set plan = 'profissional', current_period_start = now(), current_period_end = now() + interval '1 month'
  where business_id = (select b from ids);
do $$ begin
  perform pg_temp.expect_error('ciclo com fim antes do início',
    $q$update subscriptions set current_period_start = now(), current_period_end = now() - interval '1 day'$q$, '23514');
  raise notice 'ok: planos antigos preservados, novos planos e ciclo aceitos';
end $$;

-- ---------------------------------------------------------------- validade e encerramento das concessões
set role service_role;
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  select a, 'adjustment', 3, now() + interval '1 day', now() + interval '2 days' from ids;   -- futura
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  select a, 'adjustment', 4, now() - interval '2 days', now() - interval '1 day' from ids;  -- vencida
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  select a, 'adjustment', 5, now() - interval '1 day', now() + interval '30 days' from ids; -- a expirar
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  select a, 'adjustment', 6, now() - interval '1 day', now() + interval '30 days' from ids; -- a revogar
create temp view adj as
  select (select id from credit_grants where source = 'adjustment' and quantity = 3) as futura,
         (select id from credit_grants where source = 'adjustment' and quantity = 4) as vencida,
         (select id from credit_grants where source = 'adjustment' and quantity = 5) as expira,
         (select id from credit_grants where source = 'adjustment' and quantity = 6) as revoga;

do $$ begin
  perform pg_temp.expect_error('consumo antes do início da validade',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, futura, 'consume', -1, msg_a from ids, adj$q$, '23514');
  perform pg_temp.expect_error('consumo depois do vencimento',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, vencida, 'consume', -1, msg_a from ids, adj$q$, '23514');
end $$;

-- Expiração com saldo parcial: só aceita o saldo inteiro
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, expira, 'consume', -2, msg_a from ids, adj;
do $$ begin
  perform pg_temp.expect_error('expiração parcial',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select a, expira, 'expire', -1 from ids, adj$q$, '23514');
end $$;
insert into credit_ledger (business_id, grant_id, entry_type, amount) select a, expira, 'expire', -3 from ids, adj;
do $$ begin
  if (select remaining from credit_grants where id = (select expira from adj)) <> 0 then raise exception 'FALHA: expiração deve zerar a concessão'; end if;
  perform pg_temp.expect_error('estorno após expiração',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, expira, 'refund', 1, msg_a from ids, adj$q$, '23514');
  perform pg_temp.expect_error('consumo após expiração',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, expira, 'consume', -1, msg_a from ids, adj$q$, '23514');
  perform pg_temp.expect_error('revogação após expiração',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select a, expira, 'revoke', -1 from ids, adj$q$, '23514');
  raise notice 'ok: expiração zera e encerra a concessão';
end $$;

-- Revogação com saldo parcial: só aceita o saldo inteiro
insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, revoga, 'consume', -2, msg_a from ids, adj;
do $$ begin
  perform pg_temp.expect_error('revogação parcial',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount) select a, revoga, 'revoke', -2 from ids, adj$q$, '23514');
end $$;
insert into credit_ledger (business_id, grant_id, entry_type, amount) select a, revoga, 'revoke', -4 from ids, adj;
do $$ begin
  if (select remaining from credit_grants where id = (select revoga from adj)) <> 0 then raise exception 'FALHA: revogação deve zerar a concessão'; end if;
  perform pg_temp.expect_error('estorno após revogação',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, revoga, 'refund', 1, msg_a from ids, adj$q$, '23514');
  raise notice 'ok: revogação zera e encerra a concessão';
end $$;
reset role;

-- Consumo após revogação (concessão revogada sem consumo prévio)
set role service_role;
insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  select a, 'adjustment', 7, now() - interval '1 day', now() + interval '30 days' from ids;
insert into credit_ledger (business_id, grant_id, entry_type, amount)
  select a, (select id from credit_grants where source = 'adjustment' and quantity = 7), 'revoke', -7 from ids;
do $$ begin
  perform pg_temp.expect_error('consumo após revogação',
    $q$insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id) select a, (select id from credit_grants where source = 'adjustment' and quantity = 7), 'consume', -1, msg_a from ids$q$, '23514');
end $$;
reset role;

-- ---------------------------------------------------------------- invariante: remaining = soma do ledger
do $$
declare divergent int;
begin
  select count(*) into divergent
    from credit_grants g
   where g.remaining <> (select coalesce(sum(l.amount), 0) from credit_ledger l where l.grant_id = g.id);
  if divergent > 0 then raise exception 'FALHA: % concessão(ões) com remaining diferente do ledger', divergent; end if;
  if exists (select 1 from credit_grants g where not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type = 'grant')) then
    raise exception 'FALHA: concessão sem lançamento grant';
  end if;
  raise notice 'ok: remaining confere com o ledger em todas as % concessões', (select count(*) from credit_grants);
end $$;
