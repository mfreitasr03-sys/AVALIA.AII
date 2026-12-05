-- Testes de permissão (GRANTs + RLS). Rodado por scripts/test-db.sh depois das migrações.
-- Cada verificação levanta exceção se o resultado não for o esperado.

create function pg_temp.expect_denied(label text, stmt text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FALHA: deveria ser negado: %', label;
exception
  when insufficient_privilege then raise notice 'ok (negado): %', label;
end $$;

create function pg_temp.expect_ok(label text, stmt text) returns void language plpgsql as $$
begin
  execute stmt;
  raise notice 'ok (permitido): %', label;
end $$;

insert into auth.users values
  ('00000000-0000-0000-0000-0000000000a1', '{"business_name":"Perm A"}'),
  ('00000000-0000-0000-0000-0000000000a2', '{"business_name":"Perm B"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente ' || name, '+55219000000' || (ascii(right(name, 1)) - 60), now(), 'manual' from businesses where name like 'Perm %';
insert into appointments (business_id, customer_id, served_at)
  select business_id, id, now() from customers where business_id in (select id from businesses where name like 'Perm %');
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
  select business_id, id, customer_id, now(), 'PERM000' || row_number() over () from appointments
  where business_id in (select id from businesses where name like 'Perm %');
insert into webhook_events (provider, external_id, event_type, payload) values ('zapi', 'perm-1', 'x', '{}');

-- ---------------------------------------------------------------- anon
set role anon;
select pg_temp.expect_denied('anon lê businesses', 'select 1 from businesses');
select pg_temp.expect_denied('anon lê messages', 'select 1 from messages');
select pg_temp.expect_denied('anon chama connect_whatsapp', $$select connect_whatsapp('ABCDEFGH12', 'tokentoken')$$);
reset role;

-- ---------------------------------------------------------------- authenticated (dono A)
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000a1';
do $$ begin
  if (select count(*) from businesses) <> 1 then raise exception 'FALHA: RLS deveria mostrar só o próprio negócio'; end if;
  if (select count(*) from messages) <> 1 then raise exception 'FALHA: RLS deveria mostrar só as próprias mensagens'; end if;
  raise notice 'ok: RLS mostra só o negócio e as mensagens do dono';
end $$;
select pg_temp.expect_ok('dono lê o painel (subscriptions, whatsapp_connections, customers, appointments)',
  'select (select count(*) from subscriptions), (select count(*) from whatsapp_connections), (select count(*) from customers), (select count(*) from appointments)');
select pg_temp.expect_ok('dono atualiza nome e onboarding', $$update businesses set name = 'Perm A2', onboarding_step = 1$$);
select pg_temp.expect_ok('dono cria e edita template', $$insert into templates (business_id, segment, name, body, is_active) values (my_business_id(), 'salao', 'M', 'Oi {link_avaliacao}', true); update templates set body = 'Ola {link_avaliacao}' where business_id = my_business_id()$$);
select pg_temp.expect_ok('dono conecta WhatsApp (RPC)', $$select connect_whatsapp('ABCDEFGH12', 'tokentoken')$$);
select pg_temp.expect_denied('dono insere negócio', $$insert into businesses (owner_id, name) values (auth.uid(), 'X')$$);
select pg_temp.expect_denied('dono altera limite mensal', 'update businesses set monthly_send_limit = 99999');
select pg_temp.expect_denied('dono insere mensagem', $$insert into messages (business_id, appointment_id, customer_id, scheduled_for, token) select business_id, appointment_id, customer_id, now(), 'HACK0001' from messages limit 1$$);
select pg_temp.expect_denied('dono altera status de mensagem', $$update messages set status = 'sent'$$);
select pg_temp.expect_denied('dono altera conexão do WhatsApp', $$update whatsapp_connections set status = 'connected'$$);
select pg_temp.expect_denied('dono insere opt-out', $$insert into opt_outs (business_id, phone_e164, source) values (my_business_id(), '+5521900000009', 'owner')$$);
select pg_temp.expect_denied('dono lê webhook_events', 'select 1 from webhook_events');
select pg_temp.expect_denied('dono lê credenciais', 'select * from get_whatsapp_credentials(my_business_id())');
select pg_temp.expect_denied('dono reserva fila', 'select * from claim_due_messages(1)');
select pg_temp.expect_denied('dono consulta contagem de outro negócio', $$select sent_this_month((select id from businesses limit 1))$$);
select pg_temp.expect_denied('dono registra clique direto', $$select register_click('PERM0001', 'x', null, false)$$);
-- Exclusão LGPD: apaga o cliente e, em cascata, atendimentos e mensagens
select pg_temp.expect_ok('dono exclui dados do titular (cascata)', 'delete from customers');
do $$ begin
  if (select count(*) from messages) <> 0 then raise exception 'FALHA: cascata não apagou mensagens'; end if;
  raise notice 'ok: cascata apagou atendimentos e mensagens do dono';
end $$;
reset role;

do $$ begin
  if (select count(*) from messages m join businesses b on b.id = m.business_id where b.name = 'Perm B') <> 1 then
    raise exception 'FALHA: exclusão do dono A afetou o negócio B';
  end if;
  raise notice 'ok: negócio B intacto';
end $$;

-- ---------------------------------------------------------------- service_role
set role service_role;
select pg_temp.expect_ok('servidor lê e escreve mensagens', $$update messages set failed_reason = 'x' where token like 'PERM%'$$);
select pg_temp.expect_ok('servidor grava webhook_events', $$insert into webhook_events (provider, external_id, event_type, payload) values ('zapi', 'perm-2', 'x', '{}')$$);
select pg_temp.expect_ok('servidor usa as funções do worker', $$select sent_this_month((select id from businesses limit 1)), (select count(*) from claim_due_messages(0)), register_click('naoexiste', 'x', null, false)$$);
select pg_temp.expect_ok('servidor lê credenciais', $$select * from get_whatsapp_credentials((select id from businesses limit 1))$$);
reset role;
