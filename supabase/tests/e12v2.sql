-- Testes da E12v.2 (Evolution, validação): schema/RPCs sem chamador novo.
-- Rodado por scripts/test-db.sh depois das migrações. Cada verificação levanta
-- exceção se o resultado não for o esperado.

create function pg_temp.assert_eq(label text, got text, want text) returns void language plpgsql as $$
begin
  if got is distinct from want then
    raise exception 'FALHA %: esperado %, veio %', label, want, coalesce(got, 'null');
  end if;
  raise notice 'ok: %', label;
end $$;

create function pg_temp.biz(p_name text) returns uuid language sql as $$
  select id from businesses where name = p_name
$$;

-- Negócio + cliente + atendimento + mensagem agendada; devolve o id da mensagem.
create function pg_temp.mk_message(p_business text, p_phone text, p_token text)
returns uuid language plpgsql as $$
declare v_biz uuid := pg_temp.biz(p_business); v_cust uuid; v_appt uuid; v_msg uuid;
begin
  insert into customers (business_id, name, phone_e164, consent_at, consent_source)
  values (v_biz, 'Cliente ' || p_token, p_phone, now(), 'manual')
  on conflict (business_id, phone_e164) do update set name = excluded.name
  returning id into v_cust;
  insert into appointments (business_id, customer_id, served_at)
  values (v_biz, v_cust, now() - interval '3 hours') returning id into v_appt;
  insert into messages (business_id, appointment_id, customer_id, scheduled_for, token)
  values (v_biz, v_appt, v_cust, now() - interval '1 minute', p_token)
  returning id into v_msg;
  return v_msg;
end $$;

insert into auth.users values
  ('00000000-0000-0000-0000-00000000e201', '{"business_name":"E12v A"}'),
  ('00000000-0000-0000-0000-00000000e202', '{"business_name":"E12v B"}'),
  ('00000000-0000-0000-0000-00000000e203', '{"business_name":"E12v C"}'),
  ('00000000-0000-0000-0000-00000000e204', '{"business_name":"E12v D"}'),
  ('00000000-0000-0000-0000-00000000e205', '{"business_name":"E12v E"}'),
  ('00000000-0000-0000-0000-00000000e206', '{"business_name":"E12v F"}'),
  ('00000000-0000-0000-0000-00000000e207', '{"business_name":"E12v G"}'),
  ('00000000-0000-0000-0000-00000000e208', '{"business_name":"E12v H"}');

-- ============================================================ canonização
-- Mesmos vetores de canonicalPhoneBR no app (validation.test.ts).
do $$
declare v record;
begin
  for v in select * from (values
    ('+5521999991234', '+5521999991234'),
    ('5521999991234', '+5521999991234'),
    ('005521999991234', '+5521999991234'),
    ('(21) 99999-1234', '+5521999991234'),
    ('21 99999 1234', '+5521999991234'),
    ('+552188881234', '+5521988881234'),
    ('552188881234', '+5521988881234'),
    ('00552188881234', '+5521988881234'),
    ('(21) 8888-1234', '+5521988881234'),
    ('21 7777 1234', '+5521977771234'),
    ('+551166661234', '+5511966661234'),
    ('+552134567890', '+552134567890'),
    ('(11) 3456-7890', '+551134567890'),
    ('21 2345 6789', '+552123456789'),
    ('55999991234', '+5555999991234'),
    ('+14155551234', '+14155551234'),
    ('14155551234', '+14155551234'),
    ('+351912345678', '+351912345678'),
    ('00442079460958', '+442079460958'),
    ('', null), ('abc', null), ('123', null),
    ('+5500999991234', null), ('+5520999991234', null),
    ('+552112345678', null), ('+5521812345678', null),
    ('+55219999912', null), ('+012345678', null)
  ) as t(input, want) loop
    if canonical_phone_br(v.input) is distinct from v.want then
      raise exception 'FALHA canonical_phone_br(%): esperado %, veio %',
        v.input, coalesce(v.want, 'null'), coalesce(canonical_phone_br(v.input), 'null');
    end if;
  end loop;
  raise notice 'ok: vetores de canonização app x SQL (28 casos)';
end $$;

-- ============================================================ coorte e teto no banco
select pg_temp.assert_eq('teto inicial guardado no banco é 5 (D-11)',
  (select max_cohort::text from whatsapp_cohort_config), '5');
select pg_temp.assert_eq('operador baixa o teto para 2 no teste',
  set_whatsapp_cohort_cap(2, 'teste-e12v2')::text, '2');
select pg_temp.assert_eq('habilita A', enable_whatsapp_cohort(pg_temp.biz('E12v A'), null, 'teste'), 'enabled');
select pg_temp.assert_eq('habilita B', enable_whatsapp_cohort(pg_temp.biz('E12v B'), null, 'teste'), 'enabled');
select pg_temp.assert_eq('habilitar de novo é idempotente',
  enable_whatsapp_cohort(pg_temp.biz('E12v A')), 'already_enabled');
select pg_temp.assert_eq('acima do teto guardado é recusado mesmo com p_max maior',
  enable_whatsapp_cohort(pg_temp.biz('E12v C'), 30, 'teste'), 'cohort_full');
select pg_temp.assert_eq('p_max do chamador só aperta',
  enable_whatsapp_cohort(pg_temp.biz('E12v C'), 1, 'teste'), 'cohort_full');
select pg_temp.assert_eq('sobe o degrau de volta para 5',
  set_whatsapp_cohort_cap(5, 'teste-e12v2')::text, '5');
select pg_temp.assert_eq('C entra após subir o teto',
  enable_whatsapp_cohort(pg_temp.biz('E12v C'), null, 'teste'), 'enabled');

-- Fora da coorte não conecta (sem QR/instância), mesmo chamando a RPC direto.
select pg_temp.assert_eq('fora da coorte não conecta',
  (select result from begin_whatsapp_connect(
     pg_temp.biz('E12v D'), 'aval_' || repeat('d', 32), gen_random_uuid(), 'risco-v1')),
  'cohort_blocked');
do $$ begin
  if exists (select 1 from whatsapp_connections where business_id = pg_temp.biz('E12v D')) then
    raise exception 'FALHA: conexão criada fora da coorte';
  end if;
  raise notice 'ok: nenhuma linha de conexão fora da coorte';
end $$;

-- ============================================================ conectar/desconectar/revogar
select pg_temp.assert_eq('sem aceite de risco não cria instância',
  (select result from begin_whatsapp_connect(
     pg_temp.biz('E12v A'), 'aval_' || repeat('a', 32), gen_random_uuid(), null)),
  'risk_acceptance_required');
select pg_temp.assert_eq('begin cria pending_qr geração 1',
  (select result || '/' || generation from begin_whatsapp_connect(
     pg_temp.biz('E12v A'), 'aval_' || repeat('a', 32), gen_random_uuid(), 'risco-v1')),
  'ok_created/1');
select pg_temp.assert_eq('segundo clique devolve a instância vigente',
  (select result || '/' || instance_id from begin_whatsapp_connect(
     pg_temp.biz('E12v A'), 'aval_' || repeat('b', 32), gen_random_uuid(), 'risco-v1')),
  'ok_existing/aval_' || repeat('a', 32));
select pg_temp.assert_eq('evento conectado aplica e canoniza o número',
  apply_whatsapp_connection_event('aval_' || repeat('a', 32), 1, 'connected', '+552188881234'),
  'applied');
select pg_temp.assert_eq('phone_e164 gravado na forma canônica',
  (select phone_e164 from whatsapp_connections where business_id = pg_temp.biz('E12v A')),
  '+5521988881234');
select pg_temp.assert_eq('geração velha não altera a conexão',
  apply_whatsapp_connection_event('aval_' || repeat('a', 32), 99, 'disconnected'),
  'stale_generation');
select pg_temp.assert_eq('connected não regride para pending_qr',
  apply_whatsapp_connection_event('aval_' || repeat('a', 32), 1, 'pending_qr'),
  'stale_event');
select pg_temp.assert_eq('instância desconhecida não some em silêncio',
  apply_whatsapp_connection_event('aval_' || repeat('9', 32), 1, 'connected'),
  'unknown_instance');

select pg_temp.assert_eq('desconectar grava revogação e sobe a geração',
  disconnect_whatsapp(pg_temp.biz('E12v A'), 'owner_disconnect'), 'disconnected');
select pg_temp.assert_eq('desconectar de novo é idempotente',
  disconnect_whatsapp(pg_temp.biz('E12v A'), 'owner_disconnect'), 'already_disconnected');
do $$ begin
  if not exists (select 1 from whatsapp_instance_revocations
                  where instance_name = 'aval_' || repeat('a', 32) and status = 'pending') then
    raise exception 'FALHA: revogação pendente não registrada';
  end if;
  if (select generation || '/' || status || '/' || coalesce(instance_token_secret_id::text, 'sem-token')
        from whatsapp_connections where business_id = pg_temp.biz('E12v A'))
     <> '2/disconnected/sem-token' then
    raise exception 'FALHA: estado local após desconectar';
  end if;
  raise notice 'ok: revogação durável + estado local desconectado na hora';
end $$;
-- Precedência (follow-up A1/A3): evento atrasado da instância revogada nunca
-- ressuscita a conexão, mesmo com a geração vigente e antes de reconectar.
select pg_temp.assert_eq('evento de instância revogada é ignorado',
  apply_whatsapp_connection_event('aval_' || repeat('a', 32), 2, 'connected', '+5521988881234'),
  'revoked_instance');
select pg_temp.assert_eq('conexão continua desconectada',
  (select status::text from whatsapp_connections where business_id = pg_temp.biz('E12v A')),
  'disconnected');
select pg_temp.assert_eq('nome revogado não é reusado',
  (select result from begin_whatsapp_connect(
     pg_temp.biz('E12v A'), 'aval_' || repeat('a', 32), gen_random_uuid(), 'risco-v1')),
  'candidate_revoked');
select pg_temp.assert_eq('reconectar cria nome e geração novos sem tocar a revogação',
  (select result || '/' || generation from begin_whatsapp_connect(
     pg_temp.biz('E12v A'), 'aval_' || repeat('c', 32), gen_random_uuid(), null)),
  'ok_created/3');
select pg_temp.assert_eq('reconecta o mesmo número (forma com 9)',
  apply_whatsapp_connection_event('aval_' || repeat('c', 32), 3, 'connected', '+5521988881234'),
  'applied');

-- Claim/fail/confirm da revogação com fencing e backoff.
do $$
declare v_id uuid; v_token uuid;
begin
  select id, lock_token into v_id, v_token from claim_whatsapp_revocations(20)
   where instance_name = 'aval_' || repeat('a', 32);
  if v_id is null then raise exception 'FALHA: claim da revogação'; end if;
  if confirm_whatsapp_revocation(v_id, gen_random_uuid()) then
    raise exception 'FALHA: confirmou com token errado';
  end if;
  if not fail_whatsapp_revocation(v_id, v_token, 'evolution fora do ar') then
    raise exception 'FALHA: fail da revogação';
  end if;
  if exists (select 1 from claim_whatsapp_revocations(20) where id = v_id) then
    raise exception 'FALHA: revogação em backoff foi reservada de novo';
  end if;
  update whatsapp_instance_revocations set next_attempt_at = now() - interval '1 second'
   where id = v_id;
  select lock_token into v_token from claim_whatsapp_revocations(20) where id = v_id;
  if not confirm_whatsapp_revocation(v_id, v_token) then
    raise exception 'FALHA: confirmação da revogação';
  end if;
  if confirm_whatsapp_revocation(v_id, v_token) then
    raise exception 'FALHA: confirmou duas vezes';
  end if;
  raise notice 'ok: revogação com fencing, backoff e confirmação idempotente';
end $$;

-- ============================================================ try_begin_send (linearização)
-- A está conectado (instância c, geração 3) e na coorte.
do $$
declare v_msg uuid; v_attempt int;
begin
  v_msg := pg_temp.mk_message('E12v A', '+5521999990001', 'E12VA001');
  select dispatch_attempt into v_attempt from claim_message(v_msg, pg_temp.biz('E12v A'));
  if v_attempt <> 1 then raise exception 'FALHA: claim não incrementou dispatch_attempt'; end if;
  if (select result from try_begin_send(v_msg, v_attempt, 'aval_' || repeat('c', 32), 3)) <> 'ok' then
    raise exception 'FALHA: primeiro despacho deveria passar';
  end if;
  if (select dispatched_attempt from messages where id = v_msg) <> 1 then
    raise exception 'FALHA: despacho não gravado na tentativa';
  end if;
  if (select result from try_begin_send(v_msg, v_attempt, 'aval_' || repeat('c', 32), 3)) <> 'stale_attempt' then
    raise exception 'FALHA: mesma tentativa despachou duas vezes';
  end if;
  raise notice 'ok: despacho grava tentativa e não repete';
end $$;

do $$
declare v_msg uuid; v_attempt int; v_result text; v_retry timestamptz;
begin
  -- segundo disparo imediato do mesmo negócio: ritmo barra com instante permitido
  v_msg := pg_temp.mk_message('E12v A', '+5521999990002', 'E12VA002');
  select dispatch_attempt into v_attempt from claim_message(v_msg, pg_temp.biz('E12v A'));
  select result, retry_at into v_result, v_retry
    from try_begin_send(v_msg, v_attempt, 'aval_' || repeat('c', 32), 3);
  if v_result <> 'pacing' or v_retry is null or v_retry <= now() then
    raise exception 'FALHA: pacing sem retry_at futuro';
  end if;
  raise notice 'ok: ritmo imposto no banco com retry_at';

  -- opt-out commitado antes do despacho barra (inserido direto após o claim,
  -- como um SAIR que chegou entre decide e despacho)
  update whatsapp_connections set next_allowed_send_at = null
   where business_id = pg_temp.biz('E12v A');
  insert into opt_outs (business_id, phone_e164, source)
  values (pg_temp.biz('E12v A'), '+5521999990002', 'whatsapp_reply');
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('c', 32), 3)) <> 'opted_out' then
    raise exception 'FALHA: opt-out não barrou o despacho';
  end if;
  raise notice 'ok: SAIR antes do despacho barra o envio';

  -- geração/instância velha e teto diário
  v_msg := pg_temp.mk_message('E12v A', '+5521999990003', 'E12VA003');
  perform claim_message(v_msg, pg_temp.biz('E12v A'));
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('a', 32), 1)) <> 'stale_connection' then
    raise exception 'FALHA: instância antiga despachou';
  end if;
  update whatsapp_connections
     set dispatch_day = (now() at time zone 'America/Sao_Paulo')::date, dispatch_count = 50
   where business_id = pg_temp.biz('E12v A');
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('c', 32), 3)) <> 'daily_cap' then
    raise exception 'FALHA: teto diário não barrou';
  end if;
  update whatsapp_connections set dispatch_count = 0 where business_id = pg_temp.biz('E12v A');
  raise notice 'ok: geração velha e teto diário barrados sob trava';
end $$;

-- Fora da coorte não despacha, mesmo conectado (defesa em profundidade).
do $$
declare v_msg uuid;
begin
  insert into whatsapp_connections (business_id, provider, instance_id, status, generation)
  values (pg_temp.biz('E12v D'), 'evolution', 'aval_' || repeat('d', 32), 'connected', 1);
  v_msg := pg_temp.mk_message('E12v D', '+5521999990004', 'E12VD001');
  perform claim_message(v_msg, pg_temp.biz('E12v D'));
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('d', 32), 1)) <> 'cohort_blocked' then
    raise exception 'FALHA: fora da coorte despachou';
  end if;
  raise notice 'ok: fora da coorte não despacha';
end $$;

-- Teste RN-04: sem cliente/atendimento, teto próprio, conta ritmo e dia.
do $$
declare v_msg uuid;
begin
  insert into messages (business_id, scheduled_for, token, is_test)
  values (pg_temp.biz('E12v A'), now(), 'E12VT001', true) returning id into v_msg;
  perform claim_message(v_msg, pg_temp.biz('E12v A'));
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('c', 32), 3)) <> 'ok' then
    raise exception 'FALHA: teste deveria despachar';
  end if;
  update whatsapp_connections
     set next_allowed_send_at = null,
         test_dispatch_day = (now() at time zone 'America/Sao_Paulo')::date,
         test_dispatch_count = 5
   where business_id = pg_temp.biz('E12v A');
  insert into messages (business_id, scheduled_for, token, is_test)
  values (pg_temp.biz('E12v A'), now(), 'E12VT002', true) returning id into v_msg;
  perform claim_message(v_msg, pg_temp.biz('E12v A'));
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('c', 32), 3)) <> 'test_daily_cap' then
    raise exception 'FALHA: teto de testes não barrou';
  end if;
  -- check de anulabilidade: não-teste sem cliente/atendimento é recusado
  begin
    insert into messages (business_id, scheduled_for, token, is_test)
    values (pg_temp.biz('E12v A'), now(), 'E12VT003', false);
    raise exception 'FALHA: mensagem comum sem cliente foi aceita';
  exception when check_violation then null;
  end;
  raise notice 'ok: teste anulável com teto próprio; comum sem cliente recusada';
end $$;

-- Claim da fila limpa o despacho da tentativa anterior (SAIR em retry).
do $$
declare v_msg uuid; v_row messages;
begin
  v_msg := pg_temp.mk_message('E12v H', '+5521999990005', 'E12VH001');
  update messages set dispatch_attempt = 1, dispatched_attempt = 1,
                      send_dispatched_at = now()
   where id = v_msg;
  select * into v_row from claim_due_messages(50) where id = v_msg;
  if v_row.dispatch_attempt <> 2 or v_row.dispatched_attempt is not null
     or v_row.send_dispatched_at is not null then
    raise exception 'FALHA: claim não limpou o despacho anterior';
  end if;
  raise notice 'ok: claim incrementa tentativa e limpa despacho velho';
end $$;

-- ============================================================ register_opt_out canônico
do $$
declare v_cancelled int; v_msg uuid;
begin
  -- cliente cadastrado SEM o 9 (linha legada), SAIR chega COM o 9
  v_msg := pg_temp.mk_message('E12v G', '+552188880001', 'E12VG001');
  update messages set status = 'paused_quota' where id = v_msg;
  v_cancelled := register_opt_out(pg_temp.biz('E12v G'), '+5521988880001', 'whatsapp_reply');
  if v_cancelled <> 1 then raise exception 'FALHA: SAIR com 9 não cancelou paused_quota do cadastro sem 9'; end if;
  if not exists (select 1 from opt_outs where business_id = pg_temp.biz('E12v G')
                  and phone_e164 = '+5521988880001') then
    raise exception 'FALHA: opt-out não gravado na forma canônica';
  end if;

  -- sending sem despacho cancela; despachada não se recolhe
  v_msg := pg_temp.mk_message('E12v G', '+5521999990006', 'E12VG002');
  update messages set status = 'sending', dispatch_attempt = 1 where id = v_msg;
  perform pg_temp.mk_message('E12v G', '+5521999990006', 'E12VG003');
  update messages set status = 'sending', dispatch_attempt = 1, dispatched_attempt = 1,
                      send_dispatched_at = now()
   where token = 'E12VG003';
  v_cancelled := register_opt_out(pg_temp.biz('E12v G'), '5521999990006', 'whatsapp_reply');
  if v_cancelled <> 1 then raise exception 'FALHA: cancelamentos do SAIR em sending (%)', v_cancelled; end if;
  if (select status from messages where token = 'E12VG003') <> 'sending' then
    raise exception 'FALHA: mensagem despachada foi recolhida';
  end if;
  if register_opt_out(pg_temp.biz('E12v G'), 'lixo', 'whatsapp_reply') <> 0 then
    raise exception 'FALHA: telefone implausível descadastrou por chute';
  end if;
  raise notice 'ok: SAIR canônico cancela paused_quota e sending sem despacho';
end $$;

-- ============================================================ créditos: lost -> compensação
do $$
declare
  v_biz uuid := pg_temp.biz('E12v E');
  v_msg uuid; v_msg2 uuid; v_msg3 uuid; v_msg4 uuid; v_msg5 uuid; v_msg6 uuid;
  v_trial uuid; v_comp uuid;
begin
  select id into v_trial from credit_grants where business_id = v_biz and source = 'trial';

  -- reserva, concessão vence/encerra, devolução compensa uma única vez
  v_msg := pg_temp.mk_message('E12v E', '+5521999990011', 'E12VE001');
  if reserve_credit(v_msg) <> 'reserved' then raise exception 'FALHA: reserva inicial'; end if;
  update credit_grants set valid_from = now() - interval '8 days',
                           expires_at = now() - interval '1 hour' where id = v_trial;
  insert into credit_ledger (business_id, grant_id, entry_type, amount)
  select v_biz, v_trial, 'expire', -remaining from credit_grants where id = v_trial;
  if release_or_compensate(v_msg, 'teste-lost') <> 'compensated' then
    raise exception 'FALHA: lost não compensou';
  end if;
  select compensation_grant_id into v_comp from credit_compensations
   where business_id = v_biz and message_id = v_msg;
  if v_comp is null then raise exception 'FALHA: par de compensação não registrado'; end if;
  if (select source || '/' || remaining from credit_grants where id = v_comp) <> 'compensation/1' then
    raise exception 'FALHA: concessão de compensação';
  end if;
  if (select expires_at > now() + interval '179 days' from credit_grants where id = v_comp) is not true then
    raise exception 'FALHA: validade padrão de 180 dias da compensação';
  end if;
  if release_or_compensate(v_msg, 'teste-lost-de-novo') <> 'none' then
    raise exception 'FALHA: lost repetido compensou de novo';
  end if;
  if (select count(*) from credit_compensations where business_id = v_biz) <> 1 then
    raise exception 'FALHA: compensação duplicada';
  end if;

  -- retry consome a compensação de verdade (consumo antigo fechado) e o
  -- refund normal continua refund, sem nova compensação
  if reserve_credit(v_msg) <> 'reserved' then
    raise exception 'FALHA: retry reaproveitou consumo compensado ou não reservou';
  end if;
  if not exists (select 1 from credit_ledger
                  where message_id = v_msg and entry_type = 'consume' and grant_id = v_comp) then
    raise exception 'FALHA: retry não consumiu a compensação primeiro';
  end if;
  if release_or_compensate(v_msg, 'refund-normal') <> 'released' then
    raise exception 'FALHA: refund normal virou compensação';
  end if;
  if (select remaining from credit_grants where id = v_comp) <> 1 then
    raise exception 'FALHA: saldo da compensação após refund';
  end if;
  raise notice 'ok: lost compensa uma vez, retry consome a compensação, refund segue refund';

  -- falha pós-aceite estorna/compensa atomicamente uma vez
  v_msg3 := pg_temp.mk_message('E12v E', '+5521999990013', 'E12VE003');
  if reserve_credit(v_msg3) <> 'reserved' then raise exception 'FALHA: reserva pós-aceite'; end if;
  update messages set status = 'sent', sent_at = now(), provider_message_id = 'pm-e12v-1'
   where id = v_msg3;
  if release_or_compensate(v_msg3, 'nao-deveria') <> 'refused_sent' then
    raise exception 'FALHA: mensagem aceita liberou fora da RPC pós-aceite';
  end if;
  if fail_sent_message_and_release(v_biz, 'pm-e12v-1', 'provider_failure') <> 'released' then
    raise exception 'FALHA: falha pós-aceite não devolveu';
  end if;
  if fail_sent_message_and_release(v_biz, 'pm-e12v-1', 'provider_failure') <> 'already_failed' then
    raise exception 'FALHA: evento duplicado estornou de novo';
  end if;
  if fail_sent_message_and_release(v_biz, 'pm-inexistente', 'x') <> 'not_found' then
    raise exception 'FALHA: id desconhecido';
  end if;

  -- delivered não falha nem estorna
  v_msg4 := pg_temp.mk_message('E12v E', '+5521999990014', 'E12VE004');
  if reserve_credit(v_msg4) <> 'reserved' then raise exception 'FALHA: reserva delivered'; end if;
  update messages set status = 'sent', sent_at = now(), delivered_at = now(),
                      provider_message_id = 'pm-e12v-2'
   where id = v_msg4;
  if fail_sent_message_and_release(v_biz, 'pm-e12v-2', 'provider_failure') <> 'none' then
    raise exception 'FALHA: falha após delivered estornou';
  end if;
  if (select status from messages where id = v_msg4) <> 'sent' then
    raise exception 'FALHA: delivered regrediu para failed';
  end if;

  -- pós-aceite com concessão encerrada: compensa (segunda compensação do negócio)
  update credit_grants set valid_from = now() - interval '8 days',
                           expires_at = now() - interval '1 hour' where id = v_comp;
  insert into credit_ledger (business_id, grant_id, entry_type, amount)
  select v_biz, v_comp, 'expire', -remaining from credit_grants where id = v_comp;
  -- v_msg4 consumiu da compensação; sem delivered, a falha pós-aceite fecha o
  -- consumo na concessão encerrada com compensação nova.
  update messages set delivered_at = null where id = v_msg4;
  if fail_sent_message_and_release(v_biz, 'pm-e12v-2', 'provider_failure') <> 'compensated' then
    raise exception 'FALHA: pós-aceite lost não compensou';
  end if;
  if (select count(*) from credit_compensations where business_id = v_biz) <> 2 then
    raise exception 'FALHA: segunda compensação não registrada';
  end if;
  raise notice 'ok: pós-aceite atômico, delivered protegido, pós-aceite lost compensa';

  -- compensação utilizável com assinatura cancelada e visível no saldo pack+
  update subscriptions set status = 'canceled' where business_id = v_biz;
  if available_pack_credits(v_biz) < 1 then
    raise exception 'FALHA: compensação fora do saldo que destrava cancelado';
  end if;
  v_msg6 := pg_temp.mk_message('E12v E', '+5521999990016', 'E12VE006');
  if reserve_credit(v_msg6) <> 'reserved' then
    raise exception 'FALHA: compensação não utilizável com assinatura cancelada';
  end if;
  raise notice 'ok: compensação vale em qualquer status, como pacote';

  -- índice único parcial do id do provedor por negócio
  v_msg5 := pg_temp.mk_message('E12v E', '+5521999990015', 'E12VE005');
  begin
    update messages set provider_message_id = 'pm-e12v-1' where id = v_msg5;
    raise exception 'FALHA: provider_message_id duplicado no negócio';
  exception when unique_violation then null;
  end;

  -- ledger: compensate com sinal errado e em concessão aberta são recusados
  begin
    insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
    values (v_biz, v_trial, 'compensate', -1, v_msg);
    raise exception 'FALHA: compensate negativo aceito';
  exception when check_violation then null;
  end;
  v_msg2 := pg_temp.mk_message('E12v E', '+5521999990012', 'E12VE002');
  begin
    insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
    select v_biz, id, 'compensate', 1, v_msg2 from credit_grants
     where business_id = v_biz and source = 'compensation'
       and expires_at > now() order by created_at desc limit 1;
    raise exception 'FALHA: compensate em concessão aberta/vigente aceito';
  exception when check_violation then null;
  end;
  raise notice 'ok: unique do provedor e guardas do ledger compensate';
end $$;

-- ============================================================ webhook: claim/finish/fail + corroboração
do $$
declare v_id bigint; v_token uuid;
begin
  insert into webhook_events (provider, external_id, event_type, payload)
  values ('evolution', 'status:aval_x:pm1:failed', 'MESSAGES_UPDATE',
          '{"instance":"aval_x","phone_e164":"+5521999999999"}')
  returning id into v_id;
  select lock_token into v_token from claim_webhook_event('status:aval_x:pm1:failed');
  if v_token is null then raise exception 'FALHA: claim do webhook evolution'; end if;
  if exists (select 1 from claim_webhook_event('status:aval_x:pm1:failed')) then
    raise exception 'FALHA: evento reservado processou em paralelo';
  end if;
  if not finish_webhook_event(v_id, v_token, 'pending_corroboration', 15,
                              '{"instance":"aval_x"}'::jsonb) then
    raise exception 'FALHA: marcar pending_corroboration';
  end if;
  if not exists (select 1 from webhook_events where id = v_id
                  and result = 'pending_corroboration' and processed_at is null
                  and corroborate_after > now()
                  and payload ->> 'phone_e164' is null) then
    raise exception 'FALHA: estado/scrub do pending_corroboration';
  end if;
  if exists (select 1 from claim_webhook_event('status:aval_x:pm1:failed')) then
    raise exception 'FALHA: corroboração reservada antes da janela';
  end if;
  update webhook_events set corroborate_after = now() - interval '1 second' where id = v_id;
  select lock_token into v_token from claim_webhook_event('status:aval_x:pm1:failed');
  if v_token is null then raise exception 'FALHA: claim após a janela de corroboração'; end if;
  if finish_webhook_event(v_id, gen_random_uuid(), 'applied') then
    raise exception 'FALHA: finish com token de outra reserva';
  end if;
  if not finish_webhook_event(v_id, v_token, 'applied') then
    raise exception 'FALHA: finish aplicado';
  end if;
  if finish_webhook_event(v_id, v_token, 'applied') then
    raise exception 'FALHA: finish duplicado';
  end if;
  -- guarda de provider: evento de billing nunca é reservado por aqui
  insert into webhook_events (provider, external_id, event_type, payload)
  values ('asaas', 'evt-e12v-guard', 'PAYMENT_RECEIVED', '{}');
  if exists (select 1 from claim_webhook_event('evt-e12v-guard')) then
    raise exception 'FALHA: claim de webhook pegou evento de billing';
  end if;
  -- constraint: pending_corroboration com processed_at é inválido
  begin
    insert into webhook_events (provider, external_id, event_type, payload, result, processed_at)
    values ('evolution', 'status:aval_x:pm2:failed', 'MESSAGES_UPDATE', '{}',
            'pending_corroboration', now());
    raise exception 'FALHA: pending_corroboration processado aceito';
  exception when check_violation then null;
  end;
  raise notice 'ok: webhook com fencing, corroboração e guarda de provider';
end $$;

-- ============================================================ LID e SAIR não resolvido
do $$
declare v_biz uuid := pg_temp.biz('E12v C');
begin
  if record_unresolved_opt_out(v_biz, 'lid-123', 'aval_' || repeat('e', 32)) <> 'recorded' then
    raise exception 'FALHA: registrar SAIR não resolvido';
  end if;
  if record_unresolved_opt_out(v_biz, 'lid-123', 'aval_' || repeat('e', 32)) <> 'recorded' then
    raise exception 'FALHA: reincidência do SAIR não resolvido';
  end if;
  if (select occurrences from whatsapp_unresolved_opt_outs
       where business_id = v_biz and lid = 'lid-123') <> 2 then
    raise exception 'FALHA: contagem de ocorrências';
  end if;
  if learn_whatsapp_lid(v_biz, 'lid-123', '+552188880777', 'remote_jid_alt')
     <> 'learned_opt_out_applied' then
    raise exception 'FALHA: aprender LID não reprocessou o SAIR';
  end if;
  if not exists (select 1 from opt_outs where business_id = v_biz
                  and phone_e164 = '+5521988880777') then
    raise exception 'FALHA: SAIR reprocessado não descadastrou (canônico)';
  end if;
  if record_unresolved_opt_out(v_biz, 'lid-123') <> 'resolved_via_map' then
    raise exception 'FALHA: LID conhecido não resolveu pelo mapa';
  end if;
  if learn_whatsapp_lid(v_biz, 'lid-123', '+5521999990777', 'remote_jid_alt') <> 'conflict' then
    raise exception 'FALHA: conflito de LID sobrescreveu em silêncio';
  end if;
  if (select phone_e164 from whatsapp_lid_map where business_id = v_biz and lid = 'lid-123')
     <> '+5521988880777' then
    raise exception 'FALHA: mapa alterado no conflito';
  end if;
  if (select unresolved_opt_outs_total from whatsapp_operational_metrics) < 2 then
    raise exception 'FALHA: métrica histórica de SAIR não resolvido';
  end if;
  raise notice 'ok: SAIR não resolvido contado, reprocessado ao aprender LID, conflito preserva mapa';
end $$;

-- ============================================================ sair da coorte desconecta
do $$
declare v_biz uuid := pg_temp.biz('E12v B');
begin
  insert into whatsapp_connections (business_id, provider, instance_id, status, generation)
  values (v_biz, 'evolution', 'aval_' || repeat('f', 32), 'connected', 1);
  if disable_whatsapp_cohort(v_biz) <> 'disabled' then
    raise exception 'FALHA: sair da coorte';
  end if;
  if exists (select 1 from whatsapp_cohort where business_id = v_biz) then
    raise exception 'FALHA: linha da coorte permaneceu';
  end if;
  if (select status::text from whatsapp_connections where business_id = v_biz) <> 'disconnected' then
    raise exception 'FALHA: sair da coorte não desconectou';
  end if;
  if not exists (select 1 from whatsapp_instance_revocations
                  where instance_name = 'aval_' || repeat('f', 32)
                    and reason = 'cohort_removed' and status = 'pending') then
    raise exception 'FALHA: revogação cohort_removed não registrada';
  end if;
  if disable_whatsapp_cohort(v_biz) <> 'not_in_cohort' then
    raise exception 'FALHA: segunda saída da coorte';
  end if;
  raise notice 'ok: remover da coorte desconecta e revoga na mesma operação';
end $$;

-- ============================================================ purgas
do $$
declare v_biz uuid := pg_temp.biz('E12v F');
begin
  insert into whatsapp_connections (business_id, provider, instance_id, status, generation)
  values (v_biz, 'evolution', 'aval_' || repeat('7', 32), 'connected', 1);
  insert into whatsapp_cohort (business_id, enabled_by) values (v_biz, 'teste');
  insert into whatsapp_lid_map (business_id, lid, phone_e164, source)
  values (v_biz, 'lid-purge', '+5521999990777', 'teste');
  update businesses set deleted_at = now() - interval '31 days' where id = v_biz;
  perform purge_deleted_accounts(100);
  if exists (select 1 from whatsapp_connections where business_id = v_biz) then
    raise exception 'FALHA: purga manteve conexão';
  end if;
  if exists (select 1 from whatsapp_cohort where business_id = v_biz) then
    raise exception 'FALHA: purga manteve coorte contando no teto';
  end if;
  if exists (select 1 from whatsapp_lid_map where business_id = v_biz) then
    raise exception 'FALHA: purga manteve mapa de LID';
  end if;
  if not exists (select 1 from whatsapp_instance_revocations
                  where instance_name = 'aval_' || repeat('7', 32)
                    and business_id is null and status = 'pending'
                    and reason = 'account_deleted') then
    raise exception 'FALHA: tombstone da purga sem business_id não ficou';
  end if;
  raise notice 'ok: purga garante tombstone, desliga business_id e sai da coorte';
end $$;

do $$
declare v record;
begin
  update whatsapp_instance_revocations
     set confirmed_at = now() - interval '61 days'
   where instance_name = 'aval_' || repeat('a', 32);
  insert into whatsapp_unresolved_opt_outs (business_id, lid, last_seen_at)
  values (pg_temp.biz('E12v C'), 'lid-velho', now() - interval '8 days');
  insert into webhook_events (provider, external_id, event_type, payload, created_at)
  values ('evolution', 'connection:aval_x:1:open:1', 'CONNECTION_UPDATE', '{}',
          now() - interval '8 days');
  select * into v from purge_whatsapp_operational_data();
  if v.revocations_deleted < 1 or v.unresolved_deleted < 1 or v.webhook_events_deleted < 1 then
    raise exception 'FALHA: expurgo operacional (%)', v;
  end if;
  begin
    perform purge_whatsapp_operational_data(10);
    raise exception 'FALHA: tombstone abaixo da idade do backup aceito';
  exception when invalid_parameter_value then null;
  end;
  raise notice 'ok: expurgo por retenção com mínimo de tombstone forçado';
end $$;


-- ============================================================ casos restantes da spec
-- first_connected_at: mesmo número (com/sem 9) não reinicia o aquecimento;
-- número diferente reinicia (§5.3, comparação canônica).
do $$
declare v_biz uuid := pg_temp.biz('E12v B'); v_first timestamptz;
begin
  perform enable_whatsapp_cohort(v_biz, null, 'teste');
  perform begin_whatsapp_connect(v_biz, 'aval_' || repeat('b', 32), gen_random_uuid(), 'risco-v1');
  perform apply_whatsapp_connection_event('aval_' || repeat('b', 32), 3, 'connected', '+552188880111');
  update whatsapp_connections set first_connected_at = now() - interval '10 days'
   where business_id = v_biz returning first_connected_at into v_first;
  perform apply_whatsapp_connection_event('aval_' || repeat('b', 32), 3, 'disconnected');
  perform apply_whatsapp_connection_event('aval_' || repeat('b', 32), 3, 'connected', '+5521988880111');
  if (select first_connected_at from whatsapp_connections where business_id = v_biz) <> v_first then
    raise exception 'FALHA: mesmo número na forma canônica reiniciou o aquecimento';
  end if;
  perform apply_whatsapp_connection_event('aval_' || repeat('b', 32), 3, 'connected', '+5521999990111');
  if (select first_connected_at from whatsapp_connections where business_id = v_biz) <= v_first then
    raise exception 'FALHA: troca de número não reiniciou o aquecimento';
  end if;
  raise notice 'ok: aquecimento reinicia só com troca de número (canônico)';
end $$;

-- account_deleted e desconectar entre a decisão e o despacho barram o HTTP.
do $$
declare v_biz uuid := pg_temp.biz('E12v H'); v_msg uuid;
begin
  perform enable_whatsapp_cohort(v_biz, null, 'teste');
  insert into whatsapp_connections (business_id, provider, instance_id, status, generation)
  values (v_biz, 'evolution', 'aval_' || repeat('8', 32), 'connected', 1)
  on conflict (business_id) do update
    set provider = 'evolution', instance_id = excluded.instance_id,
        status = 'connected', generation = 1, next_allowed_send_at = null;
  v_msg := pg_temp.mk_message('E12v H', '+5521999990007', 'E12VH002');
  perform claim_message(v_msg, v_biz);
  update businesses set deleted_at = now() where id = v_biz;
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('8', 32), 1)) <> 'account_deleted' then
    raise exception 'FALHA: conta excluída despachou';
  end if;
  update businesses set deleted_at = null where id = v_biz;
  perform disconnect_whatsapp(v_biz, 'owner_disconnect');
  if (select result from try_begin_send(v_msg, 1, 'aval_' || repeat('8', 32), 1)) <> 'not_connected' then
    raise exception 'FALHA: desconectar no meio não barrou o despacho';
  end if;
  raise notice 'ok: exclusão e desconexão antes do despacho barram o envio';
end $$;

-- SAIR entre o retry reagendado e o novo despacho: o claim limpa o despacho
-- velho e o register_opt_out cancela a tentativa vigente sem despacho.
do $$
declare v_biz uuid := pg_temp.biz('E12v G'); v_msg uuid; v_row messages;
begin
  v_msg := pg_temp.mk_message('E12v G', '+5521999990008', 'E12VG004');
  update messages set status = 'failed', dispatch_attempt = 1, dispatched_attempt = 1,
                      send_dispatched_at = now() where id = v_msg;
  select * into v_row from claim_message(v_msg, v_biz);
  if v_row.dispatch_attempt <> 2 or v_row.dispatched_attempt is not null then
    raise exception 'FALHA: retry não limpou o despacho da tentativa anterior';
  end if;
  if register_opt_out(v_biz, '+5521999990008', 'whatsapp_reply') < 1 then
    raise exception 'FALHA: SAIR em retry não cancelou';
  end if;
  if (select status from messages where id = v_msg) <> 'skipped_opt_out' then
    raise exception 'FALHA: mensagem do retry não virou skipped_opt_out';
  end if;
  raise notice 'ok: SAIR em retry barra a nova tentativa';
end $$;

-- D-9 opção (c): p_compensate=false fecha o consumo sem crédito novo
-- (perda aceita seria escrita nos Termos; o padrão continua compensar).
insert into auth.users values
  ('00000000-0000-0000-0000-00000000e209', '{"business_name":"E12v I"}');
do $$
declare v_biz uuid := pg_temp.biz('E12v I'); v_msg uuid; v_trial uuid;
begin
  select id into v_trial from credit_grants where business_id = v_biz and source = 'trial';
  v_msg := pg_temp.mk_message('E12v I', '+5521999990019', 'E12VI001');
  if reserve_credit(v_msg) <> 'reserved' then raise exception 'FALHA: reserva D-9c'; end if;
  update credit_grants set valid_from = now() - interval '8 days',
                           expires_at = now() - interval '1 hour' where id = v_trial;
  insert into credit_ledger (business_id, grant_id, entry_type, amount)
  select v_biz, v_trial, 'expire', -remaining from credit_grants where id = v_trial;
  if release_or_compensate(v_msg, 'd9c', 180, false) <> 'lost' then
    raise exception 'FALHA: D-9c deveria fechar como lost';
  end if;
  if exists (select 1 from credit_compensations where business_id = v_biz) then
    raise exception 'FALHA: D-9c criou compensação';
  end if;
  if release_or_compensate(v_msg, 'd9c-de-novo', 180, false) <> 'none' then
    raise exception 'FALHA: D-9c repetido não é none';
  end if;
  if reserve_credit(v_msg) <> 'no_credit' then
    raise exception 'FALHA: retry após D-9c reaproveitou consumo fechado';
  end if;
  raise notice 'ok: D-9c fecha o consumo sem duplicar e sem crédito novo';
end $$;

-- ============================================================ correções da auditoria da E12v.2
-- MÉDIO-2: troca de número passando por desconectar -> begin -> conectar
-- reinicia o aquecimento; mesmo número (com/sem 9) pela mesma sequência, não.
-- (B está conectado no número +5521999990111 desde o bloco de aquecimento.)
do $$
declare v_biz uuid := pg_temp.biz('E12v B'); v_first timestamptz; v_gen bigint;
begin
  update whatsapp_connections set first_connected_at = now() - interval '10 days'
   where business_id = v_biz returning first_connected_at into v_first;

  if disconnect_whatsapp(v_biz, 'owner_disconnect') <> 'disconnected' then
    raise exception 'FALHA: desconectar p/ reconectar mesmo número';
  end if;
  select generation into v_gen
    from begin_whatsapp_connect(v_biz, 'aval_' || repeat('1', 32), gen_random_uuid(), null);
  if (select phone_e164 from whatsapp_connections where business_id = v_biz) <> '+5521999990111' then
    raise exception 'FALHA: begin apagou o último número conhecido (MÉDIO-2)';
  end if;
  if apply_whatsapp_connection_event('aval_' || repeat('1', 32), v_gen, 'connected', '+552199990111')
     <> 'applied' then
    raise exception 'FALHA: reconectar mesmo número sem o 9';
  end if;
  if (select first_connected_at from whatsapp_connections where business_id = v_biz) <> v_first then
    raise exception 'FALHA: mesmo número via begin reiniciou o aquecimento';
  end if;

  if disconnect_whatsapp(v_biz, 'owner_disconnect') <> 'disconnected' then
    raise exception 'FALHA: desconectar p/ trocar de número';
  end if;
  select generation into v_gen
    from begin_whatsapp_connect(v_biz, 'aval_' || repeat('2', 32), gen_random_uuid(), null);
  if apply_whatsapp_connection_event('aval_' || repeat('2', 32), v_gen, 'connected', '+5521988880222')
     <> 'applied' then
    raise exception 'FALHA: conectar número novo via begin';
  end if;
  if (select first_connected_at from whatsapp_connections where business_id = v_biz) <= v_first then
    raise exception 'FALHA: número novo via begin herdou o aquecimento do antigo (MÉDIO-2)';
  end if;
  raise notice 'ok: aquecimento reinicia na troca de número via begin, não no mesmo número';
end $$;

-- MÉDIO-1: ordem de consumo da spec §4.8 — compensação no primeiro grupo
-- COM trial/ciclo, por vencimento; pacote/ajuste depois.
insert into auth.users values
  ('00000000-0000-0000-0000-00000000e210', '{"business_name":"E12v J"}');
do $$
declare v_biz uuid := pg_temp.biz('E12v J'); v_trial uuid; v_comp uuid; v_msg uuid;
begin
  select id into v_trial from credit_grants where business_id = v_biz and source = 'trial';
  update subscriptions set trial_ends_at = now() + interval '2 days' where business_id = v_biz;
  update credit_grants set expires_at = now() + interval '2 days' where id = v_trial;
  insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  values (v_biz, 'compensation', 5, now(), now() + interval '180 days')
  returning id into v_comp;
  -- ajuste vence antes de todos, mas é do grupo seguinte
  insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
  values (v_biz, 'adjustment', 5, now(), now() + interval '1 day');

  v_msg := pg_temp.mk_message('E12v J', '+5521999990021', 'E12VJ001');
  if reserve_credit(v_msg) <> 'reserved' then raise exception 'FALHA: reserva MÉDIO-1'; end if;
  if not exists (select 1 from credit_ledger
                  where message_id = v_msg and entry_type = 'consume' and grant_id = v_trial) then
    raise exception 'FALHA: compensação de 180d consumida antes do ciclo que vence em 2d (MÉDIO-1)';
  end if;

  update credit_grants set valid_from = now() - interval '8 days',
                           expires_at = now() - interval '1 hour' where id = v_trial;
  v_msg := pg_temp.mk_message('E12v J', '+5521999990022', 'E12VJ002');
  if reserve_credit(v_msg) <> 'reserved' then raise exception 'FALHA: reserva MÉDIO-1 (2)'; end if;
  if not exists (select 1 from credit_ledger
                  where message_id = v_msg and entry_type = 'consume' and grant_id = v_comp) then
    raise exception 'FALHA: ajuste consumido antes da compensação do primeiro grupo (MÉDIO-1)';
  end if;
  raise notice 'ok: consumo por vencimento no primeiro grupo, ajuste depois (spec §4.8)';
end $$;

-- B-1: evento Evolution não altera conexão de outro provedor.
insert into auth.users values
  ('00000000-0000-0000-0000-00000000e211', '{"business_name":"E12v K"}');
do $$
declare v_biz uuid := pg_temp.biz('E12v K');
begin
  insert into whatsapp_connections (business_id, provider, instance_id, status, generation)
  values (v_biz, 'zapi', 'zapi-inst-e12v', 'connected', 7);
  if apply_whatsapp_connection_event('zapi-inst-e12v', 7, 'disconnected') <> 'unknown_instance' then
    raise exception 'FALHA: evento Evolution alterou conexão zapi (B-1)';
  end if;
  if (select status from whatsapp_connections where business_id = v_biz) <> 'connected' then
    raise exception 'FALHA: conexão zapi mudou de status (B-1)';
  end if;
  raise notice 'ok: guarda provider=evolution no evento de conexão (B-1)';
end $$;

-- B-2: failed_reason segue o resultado real — 'lost' não diz que devolveu;
-- released/compensated continuam dizendo.
insert into auth.users values
  ('00000000-0000-0000-0000-00000000e212', '{"business_name":"E12v L"}');
do $$
declare v_biz uuid := pg_temp.biz('E12v L'); v_trial uuid; v_msg uuid;
begin
  select id into v_trial from credit_grants where business_id = v_biz and source = 'trial';
  v_msg := pg_temp.mk_message('E12v L', '+5521999990023', 'E12VL001');
  if reserve_credit(v_msg) <> 'reserved' then raise exception 'FALHA: reserva B-2'; end if;
  update credit_grants set valid_from = now() - interval '8 days',
                           expires_at = now() - interval '1 hour' where id = v_trial;
  insert into credit_ledger (business_id, grant_id, entry_type, amount)
  select v_biz, v_trial, 'expire', -remaining from credit_grants where id = v_trial;
  update messages set status = 'sent', sent_at = now(), provider_message_id = 'pm-e12v-lost'
   where id = v_msg;
  if fail_sent_message_and_release(v_biz, 'pm-e12v-lost', 'provider_failure', 180, false) <> 'lost' then
    raise exception 'FALHA: pós-aceite sem compensar deveria ser lost (B-2)';
  end if;
  if (select failed_reason from messages where id = v_msg) like '%devolvido%' then
    raise exception 'FALHA: lost diz ao dono que o crédito foi devolvido (B-2)';
  end if;
  if (select failed_reason from messages where provider_message_id = 'pm-e12v-1')
     not like '%O crédito foi devolvido.%'
     or (select failed_reason from messages where provider_message_id = 'pm-e12v-2')
     not like '%O crédito foi devolvido.%' then
    raise exception 'FALHA: released/compensated perderam o aviso de devolução (B-2)';
  end if;
  raise notice 'ok: failed_reason segue o resultado real do estorno (B-2)';
end $$;

-- ============================================================ RLS/grants das tabelas e RPCs novas
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-00000000e201';
do $$ begin
  if (select count(*) from whatsapp_cohort) <> 1 then
    raise exception 'FALHA: dono deveria ler só a própria linha da coorte';
  end if;
  raise notice 'ok: RLS da coorte mostra só a própria linha';
end $$;
create function pg_temp.expect_denied(label text, stmt text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FALHA: deveria ser negado: %', label;
exception
  when insufficient_privilege then raise notice 'ok (negado): %', label;
end $$;
select pg_temp.expect_denied('dono lê revogações', 'select 1 from whatsapp_instance_revocations');
select pg_temp.expect_denied('dono lê mapa de LID', 'select 1 from whatsapp_lid_map');
select pg_temp.expect_denied('dono lê SAIR não resolvido', 'select 1 from whatsapp_unresolved_opt_outs');
select pg_temp.expect_denied('dono lê compensações', 'select 1 from credit_compensations');
select pg_temp.expect_denied('dono lê métricas operacionais', 'select 1 from whatsapp_operational_metrics');
select pg_temp.expect_denied('dono se habilita na coorte',
  $$insert into whatsapp_cohort (business_id) values (my_business_id())$$);
select pg_temp.expect_denied('dono chama try_begin_send',
  $$select * from try_begin_send(gen_random_uuid(), 1, 'aval_x', 1)$$);
select pg_temp.expect_denied('dono chama release_or_compensate',
  $$select release_or_compensate(gen_random_uuid())$$);
select pg_temp.expect_denied('dono chama begin_whatsapp_connect',
  $$select * from begin_whatsapp_connect(my_business_id(), 'aval_' || repeat('a', 32), gen_random_uuid(), 'v1')$$);
select pg_temp.expect_denied('dono chama canonical_phone_br',
  $$select canonical_phone_br('+5521999991234')$$);
select pg_temp.expect_denied('dono chama disconnect_whatsapp',
  $$select disconnect_whatsapp(my_business_id())$$);
select pg_temp.expect_denied('dono chama fail_sent_message_and_release',
  $$select fail_sent_message_and_release(my_business_id(), 'pm', 'x')$$);
select pg_temp.expect_denied('dono se habilita via RPC da coorte',
  $$select enable_whatsapp_cohort(my_business_id())$$);
select pg_temp.expect_denied('dono altera o teto da coorte',
  $$select set_whatsapp_cohort_cap(999)$$);
select pg_temp.expect_denied('dono sai da coorte via RPC',
  $$select disable_whatsapp_cohort(my_business_id())$$);
select pg_temp.expect_denied('dono reserva revogações',
  $$select * from claim_whatsapp_revocations()$$);
select pg_temp.expect_denied('dono reserva evento de webhook',
  $$select * from claim_webhook_event('status:x')$$);
select pg_temp.expect_denied('dono aprende LID',
  $$select learn_whatsapp_lid(my_business_id(), 'lid', '+5521999999999')$$);
select pg_temp.expect_denied('dono registra SAIR não resolvido',
  $$select record_unresolved_opt_out(my_business_id(), 'lid')$$);
select pg_temp.expect_denied('dono expurga dados operacionais',
  $$select * from purge_whatsapp_operational_data()$$);
reset role;

set role anon;
select pg_temp.expect_denied('anon lê coorte', 'select 1 from whatsapp_cohort');
reset role;

set role service_role;
do $$ begin
  if (select cohort_cap from whatsapp_operational_metrics) <> 5 then
    raise exception 'FALHA: métricas operacionais para service_role';
  end if;
  raise notice 'ok: service_role lê métricas operacionais';
end $$;
reset role;
