-- Testes de envio incerto (send_uncertain). Rodado por scripts/test-db.sh.
create function pg_temp.check(label text, ok boolean) returns void language plpgsql as $$
begin
  if not ok then raise exception 'FALHA: %', label; end if;
  raise notice 'ok: %', label;
end $$;

insert into auth.users values ('00000000-0000-0000-0000-0000000000e1', '{"business_name":"Incerto"}');
insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  select id, 'Cliente', '+5521911114444', now(), 'manual' from businesses where name = 'Incerto';
insert into appointments (business_id, customer_id, served_at)
  select c.business_id, c.id, now() - interval '3 hours' from customers c join businesses b on b.id = c.business_id where b.name = 'Incerto';
insert into messages (business_id, appointment_id, customer_id, scheduled_for, token, status, claimed_at)
  select a.business_id, a.id, a.customer_id, now() - interval '1 hour', 'UNCRT001', 'sending', now() - interval '11 minutes'
  from appointments a join businesses b on b.id = a.business_id where b.name = 'Incerto';
-- o envio interrompido já tinha reservado o crédito
set role service_role;
select pg_temp.check('crédito reservado antes da interrupção', reserve_credit((select id from messages where token = 'UNCRT001')) = 'reserved');

select pg_temp.check('cron não reserva a mensagem presa',
  not exists (select 1 from claim_due_messages(50) where token = 'UNCRT001'));
select pg_temp.check('mensagem presa em sending vira send_uncertain',
  (select status from messages where token = 'UNCRT001') = 'send_uncertain');
select pg_temp.check('cron nunca reserva send_uncertain (mesmo vencida)',
  not exists (select 1 from claim_due_messages(50) where token = 'UNCRT001'));
select pg_temp.check('reenvio sem confirmação é recusado',
  not exists (select 1 from claim_message((select id from messages where token = 'UNCRT001'), (select id from businesses where name = 'Incerto'))));
select pg_temp.check('reenvio com confirmação false explícito é recusado',
  not exists (select 1 from claim_message((select id from messages where token = 'UNCRT001'), (select id from businesses where name = 'Incerto'), false)));
select pg_temp.check('reenvio com confirmação é aceito',
  (select status from claim_message((select id from messages where token = 'UNCRT001'), (select id from businesses where name = 'Incerto'), true)) = 'sending');
select pg_temp.check('reenvio confirmado não consome crédito adicional',
  reserve_credit((select id from messages where token = 'UNCRT001')) = 'already_reserved'
  and (select count(*) from credit_ledger where message_id = (select id from messages where token = 'UNCRT001') and entry_type = 'consume') = 1);
reset role;
set role authenticated;
do $$ begin
  perform claim_message(gen_random_uuid(), gen_random_uuid(), true);
  raise exception 'FALHA: dono não deveria chamar claim_message';
exception when insufficient_privilege then raise notice 'ok (negado): dono chama claim_message';
end $$;
reset role;
