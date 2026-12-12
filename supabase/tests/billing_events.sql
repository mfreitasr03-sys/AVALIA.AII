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
create temp table q1_token as select lock_token from webhook_events where provider = 'asaas' and external_id = 'evt_q1';
select pg_temp.check('conclui com applied', finish_billing_event((pg_temp.ev('evt_q1')).id, (select lock_token from q1_token), 'applied'));
select pg_temp.check('concluído: processed_at e result; sem erro, sem reserva, sem token, sem conciliação',
  (pg_temp.ev('evt_q1')).lock_token is null and
  (pg_temp.ev('evt_q1')).processed_at is not null and (pg_temp.ev('evt_q1')).result = 'applied'
  and (pg_temp.ev('evt_q1')).locked_until is null and (pg_temp.ev('evt_q1')).reconcile_reason is null
  and (pg_temp.ev('evt_q1')).resolved_at is null);
select pg_temp.check('concluir de novo é idempotente (false)', not finish_billing_event((pg_temp.ev('evt_q1')).id, (select lock_token from q1_token), 'reconcile_duplicate_cycle'));
select pg_temp.check('resultado original mantido', (pg_temp.ev('evt_q1')).result = 'applied');
select pg_temp.check('conclui com reconcile_*: motivo padrão = resultado',
  finish_billing_event((pg_temp.ev('evt_q2')).id, (pg_temp.ev('evt_q2')).lock_token, 'reconcile_duplicate_cycle'));
select pg_temp.check('reconcile_* guarda o motivo e não é marcado como resolvido',
  (pg_temp.ev('evt_q2')).reconcile_reason = 'reconcile_duplicate_cycle' and (pg_temp.ev('evt_q2')).resolved_at is null);
select pg_temp.check('conclui com rejected_* e motivo explícito',
  finish_billing_event((pg_temp.ev('evt_q3')).id, (pg_temp.ev('evt_q3')).lock_token, 'rejected_amount', 'valor fora do catálogo'));
select pg_temp.expect_error('resultado fora do formato', $q$select finish_billing_event((pg_temp.ev('evt_q4')).id, (pg_temp.ev('evt_q4')).lock_token, 'ok')$q$, '23514');
select pg_temp.check('evento já processado não é reservado',
  not exists (select 1 from claim_billing_events(100) where external_id in ('evt_q1', 'evt_q2', 'evt_q3')));

-- ---------------------------------------------------------------- falha recuperável e limite de tentativas
select pg_temp.check('falha recuperável: continua pendente, libera a reserva e guarda o motivo técnico',
  fail_billing_event((pg_temp.ev('evt_q4')).id, (pg_temp.ev('evt_q4')).lock_token, repeat('x', 800)));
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
select fail_billing_event((pg_temp.ev('evt_q6')).id, (pg_temp.ev('evt_q6')).lock_token, 'Asaas indisponível (HTTP 503).'); -- libera a reserva feita acima
do $$ begin
  for i in 1..10 loop
    perform fail_billing_event(e.id, e.lock_token, 'Asaas indisponível (HTTP 503).') from claim_billing_events(100) e where e.external_id = 'evt_q6';
  end loop;
end $$;
select pg_temp.check('attempts para no limite', (pg_temp.ev('evt_q6')).attempts = billing_event_max_attempts());
select pg_temp.check('esgotado não é mais reservado', not exists (select 1 from claim_billing_events(100) where external_id = 'evt_q6'));

-- ---------------------------------------------------------------- fencing: A reserva → expira → B reserva → A termina tarde
insert into webhook_events (provider, external_id, event_type, payload) values ('asaas', 'evt_fence', 'PAYMENT_RECEIVED', '{"payment_id":"pay_fence"}');
create temp table fence (who text, token uuid);
grant all on fence to service_role;
insert into fence select 'A', lock_token from claim_billing_events(100) where external_id = 'evt_fence';
reset role;
update webhook_events set locked_until = now() - interval '1 second' where external_id = 'evt_fence'; -- a reserva de A expira
set role service_role;
insert into fence select 'B', lock_token from claim_billing_events(100) where external_id = 'evt_fence';
select pg_temp.check('B reservou com token novo (geração 2)',
  (select count(distinct token) from fence) = 2 and (pg_temp.ev('evt_fence')).attempts = 2
  and (pg_temp.ev('evt_fence')).lock_token = (select token from fence where who = 'B'));
select pg_temp.check('A atrasado não conclui', not finish_billing_event((pg_temp.ev('evt_fence')).id, (select token from fence where who = 'A'), 'applied'));
select pg_temp.check('A atrasado não registra falha nem libera a reserva de B',
  not fail_billing_event((pg_temp.ev('evt_fence')).id, (select token from fence where who = 'A'), 'timeout em A'));
select pg_temp.check('reserva de B intacta: sem resultado, sem erro, token e prazo de B',
  (pg_temp.ev('evt_fence')).processed_at is null and (pg_temp.ev('evt_fence')).result is null and (pg_temp.ev('evt_fence')).error is null
  and (pg_temp.ev('evt_fence')).lock_token = (select token from fence where who = 'B') and (pg_temp.ev('evt_fence')).locked_until > now());
select pg_temp.check('reserva vigente de B não é pega por terceiro', not exists (select 1 from claim_billing_events(100) where external_id = 'evt_fence'));
select pg_temp.check('B conclui', finish_billing_event((pg_temp.ev('evt_fence')).id, (select token from fence where who = 'B'), 'duplicate'));
select pg_temp.check('resultado é o de B', (pg_temp.ev('evt_fence')).result = 'duplicate' and (pg_temp.ev('evt_fence')).lock_token is null);
select pg_temp.check('A depois da conclusão de B: false', not finish_billing_event((pg_temp.ev('evt_fence')).id, (select token from fence where who = 'A'), 'applied'));
select pg_temp.check('B de novo: idempotente (false)', not finish_billing_event((pg_temp.ev('evt_fence')).id, (select token from fence where who = 'B'), 'applied'));
select pg_temp.check('resultado de B preservado', (pg_temp.ev('evt_fence')).result = 'duplicate');
select pg_temp.expect_error('token nulo', $q$select finish_billing_event((pg_temp.ev('evt_fence')).id, null, 'applied')$q$, '22023');
-- recuperação: reserva expirada e não retomada por ninguém ainda pode ser concluída pelo próprio dono
insert into webhook_events (provider, external_id, event_type, payload) values ('asaas', 'evt_fence2', 'PAYMENT_RECEIVED', '{}');
create temp table fence2 as select lock_token from claim_billing_events(100) where external_id = 'evt_fence2';
reset role;
update webhook_events set locked_until = now() - interval '1 second' where external_id = 'evt_fence2';
set role service_role;
select pg_temp.check('dono com reserva expirada, sem novo dono, conclui', finish_billing_event((pg_temp.ev('evt_fence2')).id, (select lock_token from fence2), 'applied'));
-- falha de B libera para nova tentativa (recuperação continua funcionando)
insert into webhook_events (provider, external_id, event_type, payload) values ('asaas', 'evt_fence3', 'PAYMENT_RECEIVED', '{}');
create temp table fence3 as select lock_token from claim_billing_events(100) where external_id = 'evt_fence3';
select pg_temp.check('dono registra falha e libera', fail_billing_event((pg_temp.ev('evt_fence3')).id, (select lock_token from fence3), 'Asaas indisponível (HTTP 503).'));
select pg_temp.check('evento volta a ser reservável com token novo',
  exists (select 1 from claim_billing_events(100) e where e.external_id = 'evt_fence3' and e.lock_token <> (select lock_token from fence3)));
select pg_temp.check('token antigo da falha não vale mais', not finish_billing_event((pg_temp.ev('evt_fence3')).id, (select lock_token from fence3), 'applied'));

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
select pg_temp.expect_error('dono conclui evento', $q$select finish_billing_event(1, gen_random_uuid(), 'applied')$q$, '42501');
select pg_temp.expect_error('dono registra falha', $q$select fail_billing_event(1, gen_random_uuid(), 'x')$q$, '42501');
select pg_temp.expect_error('dono lê a view', 'select * from billing_events_attention', '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon reserva eventos', 'select * from claim_billing_events(1)', '42501');
select pg_temp.expect_error('anon lê a view', 'select * from billing_events_attention', '42501');
reset role;

-- ================================================================ C3d: recuperação
-- Isolado dos eventos acima: provider próprio ('asaas_c3d'); a função não depende de provider fixo.
set role service_role;
insert into webhook_events (provider, external_id, event_type, payload, created_at) values
  ('asaas_c3d', 'r_old',   'PAYMENT_CONFIRMED', '{"payment_id":"pay_r1"}', now() - interval '10 min'),
  ('asaas_c3d', 'r_new',   'PAYMENT_REFUNDED',  '{"payment_id":"pay_r1"}', now() - interval '5 min'),
  ('asaas_c3d', 'r_other', 'PAYMENT_RECEIVED',  '{"payment_id":"pay_r2"}', now() - interval '1 min');

-- ---------------------------------------------------------------- claim_billing_event (um evento)
select pg_temp.check('claim por id: evento posterior do mesmo pagamento espera o anterior pendente',
  not exists (select 1 from claim_billing_event('asaas_c3d', 'r_new')));
select pg_temp.check('claim por id: não reservado não gasta tentativa', (select attempts from webhook_events where external_id = 'r_new') = 0);
select pg_temp.check('claim por id: só o evento pedido (outros pendentes intocados)',
  (select array_agg(external_id) from claim_billing_event('asaas_c3d', 'r_other')) = array['r_other']);
select pg_temp.check('claim por id: attempts=1, reserva e token',
  (select attempts = 1 and locked_until > now() and lock_token is not null from webhook_events where external_id = 'r_other')
  and (select attempts from webhook_events where external_id = 'r_old') = 0);
select pg_temp.check('claim por id: reservado não é reservado de novo', not exists (select 1 from claim_billing_event('asaas_c3d', 'r_other')));
select pg_temp.check('claim por id: inexistente → nada', not exists (select 1 from claim_billing_event('asaas_c3d', 'nao_existe')));
select pg_temp.expect_error('claim por id: prazo inválido', $q$select * from claim_billing_event('asaas_c3d', 'r_other', 5)$q$, '22023');

-- concluído o anterior, o posterior pode ser reservado
select finish_billing_event((select id from webhook_events where external_id = 'r_old'),
  (select lock_token from claim_billing_event('asaas_c3d', 'r_old')), 'applied');
select pg_temp.check('claim por id: anterior concluído libera o posterior',
  (select array_agg(external_id) from claim_billing_event('asaas_c3d', 'r_new')) = array['r_new']);
select pg_temp.check('claim por id: concluído não é reservado', not exists (select 1 from claim_billing_event('asaas_c3d', 'r_old')));

-- ---------------------------------------------------------------- esgotado e requeue_billing_event
-- E12v.1: requeue só vale para provider='asaas'; o esgotado de teste é Asaas.
insert into webhook_events (provider, external_id, event_type, payload, attempts, error)
values ('asaas', 'r_exh', 'PAYMENT_RECEIVED', '{"payment_id":"pay_r3"}', billing_event_max_attempts(), 'assinatura sem vínculo');
select pg_temp.check('esgotado: claim em lote não pega', not exists (select 1 from claim_billing_events(100) where external_id = 'r_exh'));
select pg_temp.check('esgotado: claim por id não pega', not exists (select 1 from claim_billing_event('asaas', 'r_exh')));
select pg_temp.check('requeue: evento não esgotado → false',
  not requeue_billing_event((select id from webhook_events where external_id = 'r_new')));
select pg_temp.check('requeue: evento concluído → false',
  not requeue_billing_event((select id from webhook_events where external_id = 'r_old')));
select pg_temp.check('requeue: esgotado → true', requeue_billing_event((select id from webhook_events where external_id = 'r_exh')));
select pg_temp.check('requeue: zera tentativas e erro, sem concluir nem alterar resultado',
  (select attempts = 0 and error is null and processed_at is null and result is null and lock_token is null
     from webhook_events where external_id = 'r_exh'));
select pg_temp.check('requeue: volta a ser reservado', (select array_agg(external_id) from claim_billing_event('asaas', 'r_exh')) = array['r_exh']);
update webhook_events set attempts = billing_event_max_attempts() where external_id = 'r_exh';
select pg_temp.check('requeue: esgotado mas com reserva vigente → false',
  not requeue_billing_event((select id from webhook_events where external_id = 'r_exh')));
reset role;

set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000a1';
select pg_temp.expect_error('dono reserva evento por id', $q$select * from claim_billing_event('asaas', 'x')$q$, '42501');
select pg_temp.expect_error('dono reabre evento', 'select requeue_billing_event(1)', '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon reserva evento por id', $q$select * from claim_billing_event('asaas', 'x')$q$, '42501');
select pg_temp.expect_error('anon reabre evento', 'select requeue_billing_event(1)', '42501');
reset role;

-- ================================================================ E12v.1: enum evolution + filtro billing provider='asaas'
-- Evento de WhatsApp (evolution/zapi/meta_cloud), mesmo esgotado, com erro ou
-- em conciliação, nunca entra na view/fila de billing nem é reenfileirado
-- como billing; evento Asaas continua entrando (spec E12v §5.2 item 2).
set role service_role;
select pg_temp.check('enum wa_provider_t tem evolution (e mantém zapi/meta_cloud)',
  'evolution'::wa_provider_t::text = 'evolution'
  and 'zapi'::wa_provider_t::text = 'zapi'
  and 'meta_cloud'::wa_provider_t::text = 'meta_cloud');
insert into webhook_events (provider, external_id, event_type, payload, attempts, error) values
  ('evolution',  'evo_esgotado',  'messages.upsert', '{}', billing_event_max_attempts(), 'falha whatsapp'),
  ('zapi',       'zapi_esgotado', 'ReceivedCallback', '{}', billing_event_max_attempts(), 'falha whatsapp'),
  ('meta_cloud', 'meta_esgotado', 'messages', '{}', billing_event_max_attempts(), 'falha whatsapp'),
  ('asaas',      'evt_e12v_esgotado', 'PAYMENT_RECEIVED', '{"payment_id":"pay_e12v"}', billing_event_max_attempts(), 'assinatura sem vínculo');
insert into webhook_events (provider, external_id, event_type, payload) values
  ('evolution', 'evo_pendente', 'messages.upsert', '{}');
insert into webhook_events (provider, external_id, event_type, payload, processed_at, result, reconcile_reason) values
  ('evolution', 'evo_conciliacao', 'messages.upsert', '{}', now(), 'reconcile_sem_vinculo', 'reconcile_sem_vinculo');
select pg_temp.check('view: evolution/zapi/meta_cloud esgotados e evolution em conciliação ficam fora',
  not exists (select 1 from billing_events_attention
               where external_id in ('evo_esgotado', 'zapi_esgotado', 'meta_esgotado', 'evo_conciliacao', 'evo_pendente')));
select pg_temp.check('view: asaas esgotado continua dentro (exhausted)',
  exists (select 1 from billing_events_attention where external_id = 'evt_e12v_esgotado' and attention = 'exhausted'));
select pg_temp.check('requeue: evolution/zapi/meta_cloud esgotados → false, tentativas intactas',
  not requeue_billing_event((select id from webhook_events where external_id = 'evo_esgotado'))
  and not requeue_billing_event((select id from webhook_events where external_id = 'zapi_esgotado'))
  and not requeue_billing_event((select id from webhook_events where external_id = 'meta_esgotado'))
  and (select count(*) from webhook_events
        where external_id in ('evo_esgotado', 'zapi_esgotado', 'meta_esgotado')
          and attempts = billing_event_max_attempts() and error is not null) = 3);
select pg_temp.check('requeue: asaas esgotado continua → true',
  requeue_billing_event((select id from webhook_events where external_id = 'evt_e12v_esgotado')));
select pg_temp.check('requeue: asaas reaberto sai da view',
  not exists (select 1 from billing_events_attention where external_id = 'evt_e12v_esgotado'));
select pg_temp.check('claim da fila de billing reserva o asaas reaberto e nenhum outro provedor',
  (with claimed as (select * from claim_billing_events(100))
   select exists (select 1 from claimed where external_id = 'evt_e12v_esgotado')
      and not exists (select 1 from claimed where provider <> 'asaas')));
select pg_temp.check('evolution pendente não foi reservado nem gastou tentativa',
  (select attempts = 0 and locked_until is null and lock_token is null
     from webhook_events where external_id = 'evo_pendente'));
reset role;
