-- Testes da fila de eventos financeiros (C3a). Rodado por scripts/test-db.sh.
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
create function pg_temp.ev(ext text) returns webhook_events language sql stable as $$
  select * from webhook_events where provider = 'asaas' and external_id = ext $$;

set role service_role;
-- Eventos de teste: só metadados (o webhook da C3c nunca grava o corpo bruto)
insert into webhook_events (provider, external_id, event_type, payload, created_at)
select 'asaas', 'evt_q' || i, 'PAYMENT_RECEIVED', jsonb_build_object('payment_id', 'pay_q' || i), now() - make_interval(mins => 20 - i)
  from generate_series(1, 6) i;
insert into webhook_events (provider, external_id, event_type, payload) values ('zapi', 'zapi-pendente', 'ReceivedCallback', '{}');

-- ---------------------------------------------------------------- reserva
select pg_temp.check('claim pega os mais antigos, incrementa attempts e reserva com prazo',
  (select array_agg(external_id order by created_at) from claim_billing_events(2)) = array['evt_q1', 'evt_q2']);
select pg_temp.check('attempts = 1 e locked_until no futuro',
  (pg_temp.ev('evt_q1')).attempts = 1 and (pg_temp.ev('evt_q1')).locked_until > now() and (pg_temp.ev('evt_q3')).attempts = 0);
select pg_temp.check('reserva vigente não é pega de novo',
  (select array_agg(external_id order by created_at) from claim_billing_events(2)) = array['evt_q3', 'evt_q4']);
select pg_temp.check('outro provedor (zapi) nunca é reservado',
  not exists (select 1 from claim_billing_events(100) where provider <> 'asaas'));
select pg_temp.expect_error('limite fora da faixa', 'select * from claim_billing_events(0)', '22023');

-- ---------------------------------------------------------------- resultados
-- (cada ação e sua verificação em instruções separadas: leituras usam o snapshot do início da instrução)
select pg_temp.check('conclui com applied', finish_billing_event((pg_temp.ev('evt_q1')).id, 'applied'));
select pg_temp.check('concluído: processed_at e result; sem erro, sem reserva, sem conciliação',
  (pg_temp.ev('evt_q1')).processed_at is not null and (pg_temp.ev('evt_q1')).result = 'applied'
  and (pg_temp.ev('evt_q1')).locked_until is null and (pg_temp.ev('evt_q1')).reconcile_reason is null
  and (pg_temp.ev('evt_q1')).resolved_at is null);
select pg_temp.check('concluir de novo é idempotente (false)', not finish_billing_event((pg_temp.ev('evt_q1')).id, 'reconcile_duplicate_cycle'));
select pg_temp.check('resultado original mantido', (pg_temp.ev('evt_q1')).result = 'applied');
select pg_temp.check('conclui com reconcile_*: motivo padrão = resultado',
  finish_billing_event((pg_temp.ev('evt_q2')).id, 'reconcile_duplicate_cycle'));
select pg_temp.check('reconcile_* guarda o motivo e não é marcado como resolvido',
  (pg_temp.ev('evt_q2')).reconcile_reason = 'reconcile_duplicate_cycle' and (pg_temp.ev('evt_q2')).resolved_at is null);
select pg_temp.check('conclui com rejected_* e motivo explícito',
  finish_billing_event((pg_temp.ev('evt_q3')).id, 'rejected_amount', 'valor fora do catálogo'));
select pg_temp.expect_error('resultado fora do formato', $q$select finish_billing_event((pg_temp.ev('evt_q4')).id, 'ok')$q$, '23514');
select pg_temp.check('evento já processado não é reservado',
  not exists (select 1 from claim_billing_events(100) where external_id in ('evt_q1', 'evt_q2', 'evt_q3')));

-- ---------------------------------------------------------------- falha recuperável e limite de tentativas
select pg_temp.check('falha recuperável: continua pendente, libera a reserva e guarda o motivo técnico',
  fail_billing_event((pg_temp.ev('evt_q4')).id, repeat('x', 800)));
select pg_temp.check('motivo truncado em 500 e sem conclusão',
  length((pg_temp.ev('evt_q4')).error) = 500 and (pg_temp.ev('evt_q4')).processed_at is null
  and (pg_temp.ev('evt_q4')).locked_until is null and (pg_temp.ev('evt_q4')).result is null);
select pg_temp.check('evento com falha volta a ser reservado', exists (select 1 from claim_billing_events(100) where external_id = 'evt_q4'));
-- reserva expirada: outro processador retoma
reset role;
update webhook_events set locked_until = now() - interval '1 second' where external_id = 'evt_q5';
set role service_role;
select pg_temp.check('reserva expirada é retomada', exists (select 1 from claim_billing_events(100) where external_id = 'evt_q5'));
select pg_temp.check('retomada incrementa attempts', (pg_temp.ev('evt_q5')).attempts = 2);
-- esgota evt_q6 até o limite
select fail_billing_event((pg_temp.ev('evt_q6')).id, 'Asaas indisponível (HTTP 503).'); -- libera a reserva feita acima
do $$ begin
  for i in 1..10 loop
    perform fail_billing_event(e.id, 'Asaas indisponível (HTTP 503).') from claim_billing_events(100) e where e.external_id = 'evt_q6';
  end loop;
end $$;
select pg_temp.check('attempts para no limite', (pg_temp.ev('evt_q6')).attempts = billing_event_max_attempts());
select pg_temp.check('esgotado não é mais reservado', not exists (select 1 from claim_billing_events(100) where external_id = 'evt_q6'));

-- ---------------------------------------------------------------- view de tratamento operacional
select pg_temp.check('view: reconcile_* e rejected_* pendentes de conciliação',
  (select array_agg(external_id || ':' || attention order by external_id) from billing_events_attention where attention = 'reconciliation')
    = array['evt_q2:reconciliation', 'evt_q3:reconciliation']);
select pg_temp.check('view: esgotado destacado', exists (select 1 from billing_events_attention where external_id = 'evt_q6' and attention = 'exhausted'));
select pg_temp.check('view: falha recuperável aparece como retrying', exists (select 1 from billing_events_attention where external_id = 'evt_q4' and attention = 'retrying'));
select pg_temp.check('view: concluído normal e zapi ficam fora',
  not exists (select 1 from billing_events_attention where external_id in ('evt_q1', 'zapi-pendente')));
select pg_temp.check('view: expõe payment_id, sem payload',
  (select payment_id from billing_events_attention where external_id = 'evt_q2') = 'pay_q2'
  and not exists (select 1 from information_schema.columns where table_name = 'billing_events_attention' and column_name = 'payload'));
reset role;

-- ---------------------------------------------------------------- resolução (só humana e só de conciliação)
select pg_temp.expect_error('resolver evento concluído normal', $q$update webhook_events set resolved_at = now() where external_id = 'evt_q1'$q$, '23514');
select pg_temp.expect_error('resolver evento pendente (só tentado)', $q$update webhook_events set resolved_at = now() where external_id = 'evt_q4'$q$, '23514');
update webhook_events set resolved_at = now() where external_id = 'evt_q2';
select pg_temp.check('conciliado sai da view', not exists (select 1 from billing_events_attention where external_id = 'evt_q2'));
select pg_temp.expect_error('reconcile sem motivo', $q$update webhook_events set reconcile_reason = null where external_id = 'evt_q3'$q$, '23514');

-- ---------------------------------------------------------------- permissões
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000a1';
select pg_temp.expect_error('dono reserva eventos', 'select * from claim_billing_events(1)', '42501');
select pg_temp.expect_error('dono conclui evento', $q$select finish_billing_event(1, 'applied')$q$, '42501');
select pg_temp.expect_error('dono registra falha', $q$select fail_billing_event(1, 'x')$q$, '42501');
select pg_temp.expect_error('dono lê a view', 'select * from billing_events_attention', '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon reserva eventos', 'select * from claim_billing_events(1)', '42501');
select pg_temp.expect_error('anon lê a view', 'select * from billing_events_attention', '42501');
reset role;
