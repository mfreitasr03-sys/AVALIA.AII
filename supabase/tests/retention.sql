-- Testes da retenção de cliques (LGPD, 90 dias). Rodado por scripts/test-db.sh.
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

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values ('00000000-0000-0000-0000-0000000006a1', '{"business_name":"Retencao A"}');
create temp table fx as
with b as (select id from businesses where name = 'Retencao A'),
     c as (insert into customers (business_id, name, phone_e164, consent_at, consent_source)
           select id, 'Cliente Retencao', '+5521900006111', now(), 'manual' from b returning id, business_id),
     a as (insert into appointments (business_id, customer_id, served_at) select business_id, id, now() - interval '120 days' from c returning id, business_id, customer_id),
     m as (insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
           select business_id, id, customer_id, now() - interval '120 days', 'RET00001' from a returning id, business_id)
select id as message_id, business_id from m;
update messages set first_clicked_at = now() - interval '100 days' where id = (select message_id from fx);
grant select on fx to service_role;

insert into click_events (message_id, business_id, clicked_at, user_agent, ip_hash)
select message_id, business_id, now() - make_interval(days => d), 'ua', 'hash' from fx, unnest(array[91, 95, 120, 89, 30, 0]) d;

-- ---------------------------------------------------------------- execução
set role service_role;
select purge_click_events(1) as n \gset
select pg_temp.check('apaga só os cliques com mais de 90 dias (3), em lotes', :n = 3);
select pg_temp.check('mantém os cliques com até 90 dias (89, 30 e 0 dias)',
  (select count(*) from click_events where message_id = (select message_id from fx)) = 3
  and not exists (select 1 from click_events where message_id = (select message_id from fx) and clicked_at < now() - interval '90 days'));
select pg_temp.check('métrica agregada preservada (messages.first_clicked_at)',
  (select first_clicked_at from messages where id = (select message_id from fx)) is not null);
select pg_temp.check('nova execução não apaga nada (idempotente)', purge_click_events() = 0);
select pg_temp.expect_error('lote inválido', $q$select purge_click_events(0)$q$, '22023');
reset role;

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000006a1';
select pg_temp.expect_error('dono não executa a retenção', $q$select purge_click_events()$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não executa a retenção', $q$select purge_click_events()$q$, '42501');
reset role;
