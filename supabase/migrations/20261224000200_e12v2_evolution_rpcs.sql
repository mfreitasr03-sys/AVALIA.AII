-- Avalia.AI — E12v.2 (Evolution, validação): RPCs de §4.8/§4.11/§4.2/§4.6 e
-- ajustes de funções existentes. Sem chamador novo: worker/UI/webhook atuais não
-- chamam as RPCs novas (E12v.4/E12v.5 ligam). Funções existentes substituídas
-- mantêm assinatura e retorno, exceto release_credit, que vira wrapper de
-- release_or_compensate conforme a spec (o worker atual ignora o retorno; o
-- consumo 'lost' passa a ser compensado em vez de ficar aberto duplicando).
--
-- Parâmetros de decisões pendentes de Marlon, com padrão conservador documentado
-- (não são decisões tomadas por ele):
--   D-9  compensação válida por 180 dias, utilizável em qualquer status
--        (p_compensation_days / p_compensate de release_or_compensate);
--   D-8  teto diário padrão 50 despachos (p_daily_cap de try_begin_send);
--   D-10 teto de testes padrão 5/dia (p_test_daily_cap);
--   D-11 teto da coorte guardado no banco, padrão 5 (whatsapp_cohort_config);
--   D-13 tombstone retido 60 dias após confirmação (purge_whatsapp_operational_data,
--        mínimo forçado de 36 dias, acima da idade máxima de backup ~35 dias);
--   D-14 SAIR não resolvido retido 7 dias e contado (portão é operacional);
--   corroboração de falha pós-aceite: janela padrão de 15 min (§4.6).
--
-- Ordem única de travas (§4.8 + follow-ups A1): negócio -> conexão -> cliente ->
-- mensagem; créditos: assinatura -> mensagem -> concessão (trigger do ledger).
-- fail_sent_message_and_release segue a mesma ordem (não trava mensagem antes
-- da assinatura), fechando o deadlock apontado na verificação focada.

-- ============================================================
-- 1. Ledger: ramo 'compensate' no trigger (§4.8)
-- ============================================================
create or replace function credit_ledger_apply() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  g credit_grants;
  consumed int;
  returned int;
  open_total int;
  closed boolean;
begin
  select * into g from credit_grants where id = new.grant_id for update;
  if g.business_id <> new.business_id then
    raise exception 'lançamento de outro negócio' using errcode = '23514';
  end if;
  if new.entry_type = 'grant' then
    if new.amount <> g.quantity then
      raise exception 'concessão deve lançar a quantidade concedida' using errcode = '23514';
    end if;
    return new; -- remaining já nasce igual a quantity
  end if;
  if new.entry_type in ('consume', 'refund', 'compensate') and new.message_id is null then
    raise exception 'consumo, estorno e compensação exigem message_id' using errcode = '23514';
  end if;
  if new.message_id is not null then
    -- trava a mensagem: serializa consumos/estornos da mesma mensagem em concessões diferentes
    perform 1 from messages where id = new.message_id and business_id = new.business_id for update;
    if not found then
      raise exception 'mensagem de outro negócio' using errcode = '23514';
    end if;
  end if;

  select exists (
    select 1 from credit_ledger where grant_id = new.grant_id and entry_type in ('expire', 'revoke')
  ) into closed;

  -- Compensação fecha consumo 'lost': permitida justamente em concessão
  -- encerrada/vencida, limitada ao consumo ainda aberto da mensagem naquela
  -- concessão, e NÃO altera remaining (não ressuscita saldo de concessão morta).
  if new.entry_type = 'compensate' then
    if not closed and now() < g.expires_at then
      raise exception 'compensação só fecha consumo de concessão encerrada ou vencida' using errcode = '23514';
    end if;
    select coalesce(-sum(amount) filter (where entry_type = 'consume'), 0),
           coalesce(sum(amount) filter (where entry_type in ('refund', 'compensate')), 0)
      into consumed, returned
      from credit_ledger where grant_id = new.grant_id and message_id = new.message_id;
    if new.amount + returned > consumed then
      raise exception 'compensação maior que o consumo em aberto da mensagem' using errcode = '23514';
    end if;
    return new;
  end if;

  if closed then
    raise exception 'concessão encerrada (expirada ou revogada)' using errcode = '23514';
  end if;

  if new.entry_type = 'consume' then
    if now() < g.valid_from or now() >= g.expires_at then
      raise exception 'concessão fora da validade' using errcode = '23514';
    end if;
    select coalesce(-sum(amount), 0) into open_total
      from credit_ledger where message_id = new.message_id
        and entry_type in ('consume', 'refund', 'compensate');
    if open_total > 0 then
      raise exception 'mensagem já tem consumo em aberto' using errcode = '23514';
    end if;
  end if;
  if new.entry_type in ('expire', 'revoke') and new.amount <> -g.remaining then
    raise exception 'expiração e revogação devem lançar todo o saldo restante (%)', g.remaining using errcode = '23514';
  end if;
  if new.entry_type = 'refund' then
    if now() >= g.expires_at then
      raise exception 'estorno em concessão vencida' using errcode = '23514';
    end if;
    select coalesce(-sum(amount) filter (where entry_type = 'consume'), 0),
           coalesce(sum(amount) filter (where entry_type in ('refund', 'compensate')), 0)
      into consumed, returned
      from credit_ledger where grant_id = new.grant_id and message_id = new.message_id;
    if new.amount + returned > consumed then
      raise exception 'estorno maior que o consumo da mensagem' using errcode = '23514';
    end if;
  end if;
  update credit_grants set remaining = remaining + new.amount where id = new.grant_id;
  return new;
end;
$$;

-- Elegibilidade: compensação como pacote (validade própria, qualquer status).
create or replace function credit_grant_eligible(g credit_grants, s subscriptions) returns boolean
  language sql stable set search_path = public as $$
  select credit_grant_usable(g)
     and case g.source
           when 'pack' then true -- validade própria, independente do status da assinatura
           when 'compensation' then true -- crédito já pago por mensagem que não saiu (D-9)
           when 'trial' then s.trial_ends_at > now()
                         and not exists (select 1 from credit_grants p
                                          where p.business_id = g.business_id
                                            and p.source = 'plan_cycle'
                                            and p.valid_from <= now())
           when 'plan_cycle' then subscription_plan_eligible(s)
           else subscription_send_eligible(s) -- adjustment
         end
$$;

-- Saldo que destrava envio em expired/canceled: pacote + compensação (§4.8).
-- Nome antigo mantido para o worker atual; alias com nome explícito ao lado.
create or replace function available_pack_credits(p_business_id uuid) returns int
  language sql stable security definer set search_path = public as $$
  select coalesce(sum(g.remaining), 0)::int
    from credit_grants g
    join subscriptions s on s.business_id = g.business_id
   where g.business_id = p_business_id and g.source in ('pack', 'compensation')
     and credit_grant_eligible(g, s)
$$;
create function available_pack_and_compensation_credits(p_business_id uuid) returns int
  language sql stable security definer set search_path = public as $$
  select available_pack_credits(p_business_id)
$$;

-- Reserva: consumo em aberto soma compensate; ordem de consumo da spec §4.8
-- (primeiro grupo por vencimento, pacote/ajuste depois).
create or replace function reserve_credit(p_message_id uuid) returns text
  language plpgsql security definer set search_path = public as $$
declare
  m messages;
  s subscriptions;
  open_total int;
  chosen uuid;
begin
  select * into m from messages where id = p_message_id;
  if not found then raise exception 'mensagem inexistente' using errcode = 'P0002'; end if;
  if m.is_test then return 'test'; end if;

  select * into s from subscriptions where business_id = m.business_id for update;
  if not found then return 'ineligible'; end if;

  select coalesce(-sum(amount), 0) into open_total
    from credit_ledger where message_id = p_message_id
      and entry_type in ('consume', 'refund', 'compensate');
  if open_total > 0 then return 'already_reserved'; end if;

  -- Spec §4.8: compensação entra no primeiro grupo COM trial/ciclo, por
  -- vencimento — uma compensação de 180 dias não pode ser consumida antes
  -- de crédito de ciclo que vence em 2 dias (o de ciclo expiraria sem uso).
  -- Pacote/ajuste só depois, também por vencimento.
  select g.id into chosen
    from credit_grants g
   where g.business_id = m.business_id and credit_grant_eligible(g, s)
   order by case when g.source in ('compensation', 'trial', 'plan_cycle') then 0
                 else 1 end,
            g.expires_at, g.created_at
   limit 1
   for update of g;

  if chosen is null then
    if not subscription_send_eligible(s) then
      return 'ineligible';
    end if;
    return 'no_credit';
  end if;

  insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (m.business_id, chosen, 'consume', -1, p_message_id);
  return 'reserved';
end;
$$;

-- ============================================================
-- 2. release_or_compensate + fail_sent_message_and_release (§4.8)
-- ============================================================
create function release_or_compensate_internal(
  p_message_id uuid,
  p_reason text,
  p_compensation_days int,
  p_compensate boolean,
  p_refuse_sent boolean
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_business_id uuid;
  m messages;
  r record;
  v_released boolean := false;
  v_compensated boolean := false;
  v_lost boolean := false;
  v_compensation_grant uuid;
begin
  select business_id into v_business_id from messages where id = p_message_id;
  if v_business_id is null then return 'none'; end if;

  -- mesma serialização de reserve_credit: assinatura -> mensagem
  perform 1 from subscriptions where business_id = v_business_id for update;
  select * into m from messages where id = p_message_id for update;
  if not found or m.is_test then return 'none'; end if;
  if p_refuse_sent and m.status = 'sent' then return 'refused_sent'; end if;

  for r in
    select l.grant_id, -sum(l.amount)::int as open_amount
      from credit_ledger l
     where l.message_id = p_message_id
       and l.entry_type in ('consume', 'refund', 'compensate')
     group by l.grant_id
    having -sum(l.amount) > 0
  loop
    if exists (select 1 from credit_ledger x
                where x.grant_id = r.grant_id and x.entry_type in ('expire', 'revoke'))
       or (select expires_at from credit_grants where id = r.grant_id) <= now() then
      -- 'lost': fecha o consumo na origem (nunca duplica em retry) e, salvo
      -- p_compensate=false (opção D-9c, perda aceita e escrita), cria a
      -- concessão de compensação única por consumo.
      insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
      values (m.business_id, r.grant_id, 'compensate', r.open_amount, p_message_id);
      if p_compensate then
        insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
        values (m.business_id, 'compensation', r.open_amount, now(),
                now() + make_interval(days => p_compensation_days))
        returning id into v_compensation_grant;
        insert into credit_compensations
          (business_id, message_id, origin_grant_id, compensation_grant_id, reason)
        values (m.business_id, p_message_id, r.grant_id, v_compensation_grant, p_reason);
        v_compensated := true;
      else
        v_lost := true;
      end if;
    else
      insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
      values (m.business_id, r.grant_id, 'refund', r.open_amount, p_message_id);
      v_released := true;
    end if;
  end loop;

  if v_released and v_compensated then return 'released_and_compensated'; end if;
  if v_compensated then return 'compensated'; end if;
  if v_released then return 'released'; end if;
  if v_lost then return 'lost'; end if;
  return 'none';
end;
$$;

create function release_or_compensate(
  p_message_id uuid,
  p_reason text default null,
  p_compensation_days int default 180,
  p_compensate boolean default true
) returns text
  language plpgsql security definer set search_path = public as $$
begin
  if p_compensation_days is null or p_compensation_days < 1 or p_compensation_days > 3650 then
    raise exception 'p_compensation_days deve estar entre 1 e 3650' using errcode = '22023';
  end if;
  return release_or_compensate_internal(
    p_message_id, p_reason, p_compensation_days, coalesce(p_compensate, true), true);
end;
$$;
comment on function release_or_compensate(uuid, text, int, boolean) is
  'E12v §4.8: única via de devolução. released|compensated|released_and_compensated|lost|none|refused_sent. Padrões D-9 pendentes: compensar, 180 dias.';

-- Convivência: a função antiga vira wrapper da nova (spec §4.8).
create or replace function release_credit(p_message_id uuid) returns text
  language sql security definer set search_path = public as $$
  select release_or_compensate(p_message_id, 'legacy_release_credit')
$$;

-- Falha pós-aceite: marca failed e estorna/compensa na mesma transação.
-- Corroboração (quando exigida, §4.6) acontece ANTES de chamar esta RPC.
create function fail_sent_message_and_release(
  p_business_id uuid,
  p_provider_message_id text,
  p_reason_code text,
  p_compensation_days int default 180,
  p_compensate boolean default true
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_message_id uuid;
  m messages;
  v_result text;
begin
  if p_compensation_days is null or p_compensation_days < 1 or p_compensation_days > 3650 then
    raise exception 'p_compensation_days deve estar entre 1 e 3650' using errcode = '22023';
  end if;
  select id into v_message_id from messages
   where business_id = p_business_id and provider_message_id = p_provider_message_id;
  if v_message_id is null then return 'not_found'; end if;

  perform 1 from subscriptions where business_id = p_business_id for update;
  select * into m from messages where id = v_message_id for update;
  if m.status = 'failed' then return 'already_failed'; end if;
  if m.status <> 'sent' or m.delivered_at is not null or m.is_test then return 'none'; end if;

  -- Estorna/compensa primeiro (mesma transação, travas já seguradas acima)
  -- para o texto ao dono seguir o resultado real: 'lost'/'none' não podem
  -- dizer que o crédito foi devolvido (B-2 da auditoria da E12v.2).
  v_result := release_or_compensate_internal(
    v_message_id, coalesce(p_reason_code, 'post_accept_failure'),
    p_compensation_days, coalesce(p_compensate, true), false);

  update messages
     set status = 'failed',
         provider_error_code = left(coalesce(p_reason_code, 'provider_failure'), 100),
         failed_reason = 'O WhatsApp não conseguiu entregar esta mensagem.'
           || case when v_result in ('released', 'compensated', 'released_and_compensated')
                   then ' O crédito foi devolvido.'
                   else '' end
   where id = v_message_id;
  if v_result = 'released_and_compensated' then return 'compensated'; end if;
  return v_result; -- released | compensated | lost | none
end;
$$;

-- ============================================================
-- 3. Claims limpando o despacho por tentativa (§4.8)
-- ============================================================
create or replace function claim_due_messages(p_limit int default 50)
  returns setof messages
  language plpgsql security definer set search_path = public as $$
begin
  update messages
     set status = 'send_uncertain',
         failed_reason = 'Envio interrompido: a mensagem pode ter sido entregue. Confira no WhatsApp antes de reenviar.'
   where status = 'sending'
     and claimed_at < now() - interval '10 minutes';

  return query
  with ranked as (
    select id,
           row_number() over (partition by business_id order by scheduled_for, created_at) as rn
    from messages
    where status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
      and scheduled_for <= now()
      and not is_test
      and exists (select 1 from businesses b
                   where b.id = messages.business_id and b.deleted_at is null)
  ),
  picked as (
    select m.id
    from messages m
    join ranked r on r.id = m.id
    where r.rn = 1
      and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
      and m.scheduled_for <= now()
      and not m.is_test
      and exists (select 1 from businesses b
                   where b.id = m.business_id and b.deleted_at is null)
    order by m.scheduled_for
    limit p_limit
    for update of m skip locked
  )
  update messages m
     set status = 'sending',
         claimed_at = now(),
         dispatch_attempt = m.dispatch_attempt + 1,
         send_dispatched_at = null,
         dispatched_attempt = null
    from picked
   where m.id = picked.id
     and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
  returning m.*;
end;
$$;

create or replace function claim_message(p_message_id uuid, p_business_id uuid, p_confirm_uncertain boolean default false)
  returns setof messages
  language sql security definer set search_path = public as $$
  update messages
     set status = 'sending',
         claimed_at = now(),
         attempts = 0,
         scheduled_for = now(),
         failed_reason = null,
         dispatch_attempt = dispatch_attempt + 1,
         send_dispatched_at = null,
         dispatched_attempt = null
   where id = p_message_id
     and business_id = p_business_id
     and (
       status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota', 'failed', 'skipped_quota')
       or (status = 'send_uncertain' and p_confirm_uncertain)
     )
     and exists (select 1 from businesses b
                  where b.id = p_business_id and b.deleted_at is null)
  returning *
$$;

-- ============================================================
-- 4. register_opt_out com trava, canonização e cancelamentos ampliados (§4.8)
--    Trava negócio -> conexão -> clientes (ordem de id), mesmo sem conexão
--    existente (follow-up A1). Cancela também paused_quota e 'sending' sem
--    despacho da tentativa vigente; despachada não se recolhe.
-- ============================================================
create or replace function register_opt_out(p_business_id uuid, p_phone_e164 text, p_source opt_out_source_t)
  returns int
  language plpgsql security definer set search_path = public as $$
declare
  v_phone text := canonical_phone_br(p_phone_e164);
  v_cancelled int;
begin
  if v_phone is null then return 0; end if; -- não descadastra por chute
  perform 1 from businesses where id = p_business_id for update;
  if not found then return 0; end if;
  perform 1 from whatsapp_connections where business_id = p_business_id for update;
  perform 1 from customers
   where business_id = p_business_id and canonical_phone_br(phone_e164) = v_phone
   order by id for update;

  insert into opt_outs (business_id, phone_e164, source)
  values (p_business_id, v_phone, p_source)
  on conflict (business_id, phone_e164) do nothing;

  update messages m
     set status = 'skipped_opt_out',
         failed_reason = 'Cliente pediu para não receber mensagens.'
    from customers c
   where c.id = m.customer_id
     and m.business_id = p_business_id
     and canonical_phone_br(c.phone_e164) = v_phone
     and (
       m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota', 'failed', 'skipped_quota')
       or (m.status = 'sending' and m.dispatched_attempt is distinct from m.dispatch_attempt)
     );
  get diagnostics v_cancelled = row_count;
  return v_cancelled;
end;
$$;

-- ============================================================
-- 5. try_begin_send: ponto de linearização do despacho (§4.8)
--    ok | pacing | daily_cap | test_daily_cap | opted_out | not_connected |
--    stale_connection | cohort_blocked | account_deleted | stale_attempt | not_found
--    stale_attempt também cobre a mensagem cancelada por um SAIR concorrente
--    (register_opt_out já gravou skipped_opt_out): o worker (E12v.5) relê o
--    status e não ressuscita a mensagem; nenhum HTTP sai nos dois casos.
--    retry_at vem preenchido em pacing/daily_cap/test_daily_cap.
-- ============================================================
create function try_begin_send(
  p_message_id uuid,
  p_dispatch_attempt int,
  p_expected_instance_id text,
  p_expected_generation bigint,
  p_daily_cap int default 50,
  p_test_daily_cap int default 5,
  p_pacing_seconds int default 60,
  p_pacing_jitter_max_seconds int default 30
) returns table (result text, retry_at timestamptz)
  language plpgsql security definer set search_path = public as $$
declare
  v_business_id uuid;
  v_customer_id uuid;
  b businesses;
  wc whatsapp_connections;
  c customers;
  m messages;
  v_today date;
  v_dispatch_count int;
  v_test_count int;
begin
  if p_daily_cap is null or p_daily_cap < 0
     or p_test_daily_cap is null or p_test_daily_cap < 0
     or p_pacing_seconds is null or p_pacing_seconds < 0 or p_pacing_seconds > 3600
     or p_pacing_jitter_max_seconds is null
     or p_pacing_jitter_max_seconds < 0 or p_pacing_jitter_max_seconds > 300 then
    raise exception 'parâmetros de ritmo/teto fora da faixa' using errcode = '22023';
  end if;

  select msg.business_id, msg.customer_id into v_business_id, v_customer_id
    from messages msg where msg.id = p_message_id;
  if v_business_id is null then
    return query select 'not_found'::text, null::timestamptz; return;
  end if;

  -- negócio (compartilhada: serializa contra exclusão/desconectar) -> conexão
  -- (exclusiva: serializa ritmo entre disparos) -> cliente -> mensagem
  select * into b from businesses where id = v_business_id for share;
  if b.deleted_at is not null then
    return query select 'account_deleted'::text, null::timestamptz; return;
  end if;
  select * into wc from whatsapp_connections where business_id = v_business_id for update;
  if v_customer_id is not null then
    select * into c from customers where id = v_customer_id for update;
  end if;
  select * into m from messages where id = p_message_id for update;

  if wc.id is null or wc.status <> 'connected' then
    return query select 'not_connected'::text, null::timestamptz; return;
  end if;
  if wc.provider <> 'evolution'
     or wc.instance_id is distinct from p_expected_instance_id
     or wc.generation is distinct from p_expected_generation then
    return query select 'stale_connection'::text, null::timestamptz; return;
  end if;
  if not exists (select 1 from whatsapp_cohort where business_id = v_business_id) then
    return query select 'cohort_blocked'::text, null::timestamptz; return;
  end if;
  if m.status <> 'sending'
     or m.dispatch_attempt is distinct from p_dispatch_attempt
     or m.dispatched_attempt is not distinct from m.dispatch_attempt then
    return query select 'stale_attempt'::text, null::timestamptz; return;
  end if;
  if not m.is_test then
    if c.id is null then
      return query select 'stale_attempt'::text, null::timestamptz; return;
    end if;
    if exists (select 1 from opt_outs o
                where o.business_id = v_business_id
                  and canonical_phone_br(o.phone_e164) = canonical_phone_br(c.phone_e164)) then
      return query select 'opted_out'::text, null::timestamptz; return;
    end if;
  end if;

  if wc.next_allowed_send_at is not null and wc.next_allowed_send_at > now() then
    return query select 'pacing'::text, wc.next_allowed_send_at; return;
  end if;

  v_today := (now() at time zone b.timezone)::date;
  v_dispatch_count := case when wc.dispatch_day = v_today then wc.dispatch_count else 0 end;
  v_test_count := case when wc.test_dispatch_day = v_today then wc.test_dispatch_count else 0 end;
  if v_dispatch_count >= p_daily_cap then
    return query select 'daily_cap'::text,
      ((v_today + 1)::timestamp at time zone b.timezone); return;
  end if;
  if m.is_test and v_test_count >= p_test_daily_cap then
    return query select 'test_daily_cap'::text,
      ((v_today + 1)::timestamp at time zone b.timezone); return;
  end if;

  update messages
     set send_dispatched_at = now(), dispatched_attempt = dispatch_attempt
   where id = p_message_id;
  update whatsapp_connections
     set last_dispatch_at = now(),
         next_allowed_send_at = now() + make_interval(
           secs => p_pacing_seconds
                   + floor(random() * (p_pacing_jitter_max_seconds + 1))::int),
         dispatch_day = v_today,
         dispatch_count = v_dispatch_count + 1,
         test_dispatch_day = case when m.is_test then v_today else test_dispatch_day end,
         test_dispatch_count = case when m.is_test then v_test_count + 1 else test_dispatch_count end
   where id = wc.id;
  return query select 'ok'::text, null::timestamptz;
end;
$$;
comment on function try_begin_send(uuid, int, text, bigint, int, int, int, int) is
  'E12v §4.8: revalida exclusão/conexão/geração/coorte/opt-out/ritmo/tetos sob trava e grava o despacho da tentativa. Padrões D-8/D-10 pendentes: 50/dia, 5 testes/dia, 60s+jitter até 30s.';

-- ============================================================
-- 6. Conexão: begin/disconnect/apply (§4.2/§4.4) e coorte (§4.11)
-- ============================================================
-- Obrigação do chamador (spec §4.2, B-3 da auditoria da E12v.2): o segredo
-- candidato criado no Vault antes de chamar só vira o segredo vigente em
-- 'ok_created'. Em qualquer outro retorno (ok_existing, candidate_*,
-- cohort_blocked, risk_acceptance_required, existing_other_provider,
-- unknown_business, account_deleted) o chamador apaga o segredo candidato
-- do Vault — senão cada clique duplo acumula segredo órfão. Cobrar teste
-- disso na fatia do chamador (E12v.4/6).
create function begin_whatsapp_connect(
  p_business_id uuid,
  p_candidate_instance text,
  p_candidate_secret_id uuid,
  p_risk_terms_version text default null
) returns table (result text, instance_id text, generation bigint, connection_status wa_status_t)
  language plpgsql security definer set search_path = public as $$
declare
  b businesses;
  wc whatsapp_connections;
  v_generation bigint;
begin
  if p_candidate_instance is null or p_candidate_instance !~ '^aval_[0-9a-f]{32}$'
     or p_candidate_secret_id is null then
    raise exception 'candidato deve ser aval_<32 hex> com segredo no Vault' using errcode = '22023';
  end if;

  select * into b from businesses where id = p_business_id for update;
  if b.id is null then
    return query select 'unknown_business'::text, null::text, null::bigint, null::wa_status_t; return;
  end if;
  if b.deleted_at is not null then
    return query select 'account_deleted'::text, null::text, null::bigint, null::wa_status_t; return;
  end if;
  if not exists (select 1 from whatsapp_cohort where business_id = p_business_id) then
    return query select 'cohort_blocked'::text, null::text, null::bigint, null::wa_status_t; return;
  end if;
  -- Nome revogado nunca é reusado: evento da instância antiga não pode casar
  -- com uma conexão nova (precedência de revogação, follow-up A1/A3).
  if exists (select 1 from whatsapp_instance_revocations r
              where r.instance_name = p_candidate_instance) then
    return query select 'candidate_revoked'::text, null::text, null::bigint, null::wa_status_t; return;
  end if;
  if exists (select 1 from whatsapp_connections other
              where other.instance_id = p_candidate_instance
                and other.business_id <> p_business_id) then
    return query select 'candidate_taken'::text, null::text, null::bigint, null::wa_status_t; return;
  end if;

  select * into wc from whatsapp_connections where business_id = p_business_id for update;
  if wc.id is not null and wc.status in ('pending_qr', 'connected') then
    if wc.provider <> 'evolution' then
      return query select 'existing_other_provider'::text, wc.instance_id, wc.generation, wc.status; return;
    end if;
    -- Dois cliques simultâneos: uma instância só; candidato é descartado pelo chamador.
    if p_risk_terms_version is not null and wc.risk_terms_version is distinct from p_risk_terms_version then
      update whatsapp_connections
         set risk_accepted_at = now(), risk_terms_version = p_risk_terms_version
       where id = wc.id;
    end if;
    return query select 'ok_existing'::text, wc.instance_id, wc.generation, wc.status; return;
  end if;

  if p_risk_terms_version is null and (wc.id is null or wc.risk_accepted_at is null) then
    return query select 'risk_acceptance_required'::text, null::text, null::bigint, null::wa_status_t; return;
  end if;

  -- Identidade da instância antiga não se perde na troca (§4.2): revogação
  -- durável antes de substituir nome/token.
  if wc.id is not null and wc.provider = 'evolution'
     and wc.instance_id is distinct from p_candidate_instance then
    insert into whatsapp_instance_revocations (instance_name, business_id, token_secret_id, reason)
    values (wc.instance_id, p_business_id, wc.instance_token_secret_id, 'replaced')
    on conflict (instance_name) do nothing;
  end if;

  v_generation := coalesce(wc.generation, 0) + 1;
  -- phone_e164 NÃO é limpo no pending_qr: ele é o último número conhecido e
  -- a referência que permite ao evento de conexão detectar troca de número
  -- e reiniciar o aquecimento (first_connected_at, §4.7/§5.3). Limpar aqui
  -- fazia desconectar→reconectar com número novo herdar a idade do antigo
  -- (MÉDIO-2 da auditoria da E12v.2). Quem mostrar o número durante o
  -- pending_qr rotula como número anterior; o evento de conexão sobrescreve.
  insert into whatsapp_connections as conn
    (business_id, provider, instance_id, instance_token_secret_id, phone_e164,
     status, status_changed_at, connected_at, generation, webhook_key_version,
     risk_accepted_at, risk_terms_version, last_error)
  values
    (p_business_id, 'evolution', p_candidate_instance, p_candidate_secret_id, wc.phone_e164,
     'pending_qr', now(), null, v_generation, 1,
     case when p_risk_terms_version is not null then now() else wc.risk_accepted_at end,
     coalesce(p_risk_terms_version, wc.risk_terms_version), null)
  on conflict (business_id) do update
    set provider = 'evolution',
        instance_id = excluded.instance_id,
        instance_token_secret_id = excluded.instance_token_secret_id,
        phone_e164 = excluded.phone_e164,
        status = 'pending_qr',
        status_changed_at = now(),
        connected_at = null,
        generation = excluded.generation,
        webhook_key_version = 1,
        risk_accepted_at = excluded.risk_accepted_at,
        risk_terms_version = excluded.risk_terms_version,
        last_error = null;
  return query select 'ok_created'::text, p_candidate_instance, v_generation, 'pending_qr'::wa_status_t;
end;
$$;

create function disconnect_whatsapp(p_business_id uuid, p_reason text default 'owner_disconnect')
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  wc whatsapp_connections;
  v_inserted int := 0;
begin
  if p_reason is null or p_reason not in
     ('owner_disconnect', 'account_deleted', 'cohort_removed', 'replaced', 'orphan') then
    raise exception 'motivo de desconexão inválido' using errcode = '22023';
  end if;
  perform 1 from businesses where id = p_business_id for update;
  if not found then return 'not_found'; end if;
  select * into wc from whatsapp_connections where business_id = p_business_id for update;
  if wc.id is null then return 'not_found'; end if;

  if wc.provider = 'evolution' then
    insert into whatsapp_instance_revocations (instance_name, business_id, token_secret_id, reason)
    values (wc.instance_id, p_business_id, wc.instance_token_secret_id, p_reason)
    on conflict (instance_name) do nothing;
    get diagnostics v_inserted = row_count;
  end if;

  if wc.status = 'disconnected' and v_inserted = 0
     and (wc.provider <> 'evolution' or wc.instance_token_secret_id is null) then
    return 'already_disconnected';
  end if;

  update whatsapp_connections
     set status = 'disconnected',
         status_changed_at = now(),
         generation = generation + 1,
         -- token Evolution vive na revogação até confirmar; referência de outro
         -- provedor fica (órfão identificável pelo nome, §5.5)
         instance_token_secret_id = case when provider = 'evolution' then null
                                         else instance_token_secret_id end
   where id = wc.id;
  return 'disconnected';
end;
$$;

-- Aplica evento/erro de conexão com precedência de revogação e guarda de
-- geração/timestamp (§4.4 + follow-up A1/A3): instância com revogação
-- pendente ou confirmada NUNCA altera a conexão, mesmo antes de reconectar.
create function apply_whatsapp_connection_event(
  p_instance_name text,
  p_generation bigint,
  p_status wa_status_t,
  p_phone_e164 text default null,
  p_error text default null,
  p_event_at timestamptz default null
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_business_id uuid;
  wc whatsapp_connections;
  v_phone text;
begin
  if exists (select 1 from whatsapp_instance_revocations r
              where r.instance_name = p_instance_name) then
    return 'revoked_instance';
  end if;
  select business_id into v_business_id from whatsapp_connections
   where instance_id = p_instance_name;
  if v_business_id is null then return 'unknown_instance'; end if;

  perform 1 from businesses where id = v_business_id for share;
  select * into wc from whatsapp_connections where instance_id = p_instance_name for update;
  if wc.id is null then return 'unknown_instance'; end if;
  -- Defesa em profundidade (B-1 da auditoria da E12v.2): evento Evolution
  -- nunca altera conexão de outro provedor, mesmo com a geração certa.
  if wc.provider <> 'evolution' then return 'unknown_instance'; end if;
  -- re-checa sob trava: desconectar concorrente pode ter revogado no meio
  if exists (select 1 from whatsapp_instance_revocations r
              where r.instance_name = p_instance_name) then
    return 'revoked_instance';
  end if;
  if wc.generation is distinct from p_generation then return 'stale_generation'; end if;
  if p_event_at is not null and p_event_at < wc.status_changed_at then return 'stale_event'; end if;

  if p_phone_e164 is not null then
    v_phone := canonical_phone_br(p_phone_e164);
    if v_phone is null then return 'invalid_phone'; end if;
  end if;

  -- máquina de estados mínima (§4.4): connected não regride para pending_qr sem
  -- ação do dono; pending_qr que recebe "desconectado" continua aguardando QR.
  if wc.status = 'connected' and p_status = 'pending_qr' then return 'stale_event'; end if;
  if wc.status = 'pending_qr' and p_status = 'disconnected' then
    update whatsapp_connections
       set last_error = left(p_error, 500), last_synced_at = now()
     where id = wc.id;
    return 'applied';
  end if;

  update whatsapp_connections
     set status = p_status,
         status_changed_at = now(),
         last_synced_at = now(),
         last_error = case when p_status = 'connected' then null else left(p_error, 500) end,
         phone_e164 = coalesce(v_phone, phone_e164),
         connected_at = case when p_status = 'connected' then now() else connected_at end,
         first_connected_at = case
           when p_status <> 'connected' then first_connected_at
           when first_connected_at is null then now()
           when v_phone is not null and phone_e164 is not null
                and canonical_phone_br(phone_e164) is distinct from v_phone then now()
           else first_connected_at end
   where id = wc.id;
  return 'applied';
end;
$$;

-- Coorte (§4.11): teto guardado no banco; p_max_cohort do chamador só pode
-- apertar, nunca afrouxar o teto vigente (follow-up A5).
create function enable_whatsapp_cohort(
  p_business_id uuid,
  p_max_cohort int default null,
  p_enabled_by text default null,
  p_note text default null
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  b businesses;
  v_cap int;
begin
  perform pg_advisory_xact_lock(hashtext('whatsapp_cohort'));
  select * into b from businesses where id = p_business_id;
  if b.id is null then return 'unknown_business'; end if;
  if b.deleted_at is not null then return 'account_deleted'; end if;
  if exists (select 1 from whatsapp_cohort where business_id = p_business_id) then
    return 'already_enabled';
  end if;
  select least(coalesce(p_max_cohort, max_cohort), max_cohort) into v_cap
    from whatsapp_cohort_config where id;
  if (select count(*) from whatsapp_cohort) >= v_cap then return 'cohort_full'; end if;
  insert into whatsapp_cohort (business_id, enabled_by, note)
  values (p_business_id, p_enabled_by, p_note);
  return 'enabled';
end;
$$;

create function set_whatsapp_cohort_cap(p_max_cohort int, p_updated_by text default null)
  returns int
  language plpgsql security definer set search_path = public as $$
begin
  if p_max_cohort is null or p_max_cohort < 0 or p_max_cohort > 10000 then
    raise exception 'p_max_cohort deve estar entre 0 e 10000' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtext('whatsapp_cohort'));
  update whatsapp_cohort_config
     set max_cohort = p_max_cohort, updated_at = now(), updated_by = p_updated_by
   where id;
  return p_max_cohort;
end;
$$;

-- Sair da coorte desconecta e revoga na mesma operação (§4.11). Ordem de
-- travas: advisory da coorte -> negócio -> conexão (via disconnect_whatsapp),
-- serializando contra begin_whatsapp_connect concorrente pelo negócio.
-- Nota (B-4 da auditoria da E12v.2): desconecta mesmo quem já estava fora
-- da coorte e só então retorna 'not_in_cohort' — "garantir desconectado".
-- Se a intenção for no-op fora da coorte, mudar aqui com teste; hoje o
-- comportamento é este, explícito.
create function disable_whatsapp_cohort(p_business_id uuid) returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_deleted int;
begin
  perform pg_advisory_xact_lock(hashtext('whatsapp_cohort'));
  perform 1 from businesses where id = p_business_id for update;
  if not found then return 'unknown_business'; end if;
  delete from whatsapp_cohort where business_id = p_business_id;
  get diagnostics v_deleted = row_count;
  perform disconnect_whatsapp(p_business_id, 'cohort_removed');
  if v_deleted = 0 then return 'not_in_cohort'; end if;
  return 'disabled';
end;
$$;

-- Revogações: claim com fencing + confirmação/falha com backoff (§4.2/§4.9).
-- Confirmar NÃO apaga a referência do segredo: quem apaga o segredo do Vault é
-- o reconciliador (E12v.4) antes de confirmar; a referência no tombstone mantém
-- o órfão identificável se a permissão de apagar não existir (§5.5).
create function claim_whatsapp_revocations(p_limit int default 20, p_lease_seconds int default 120)
  returns setof whatsapp_instance_revocations
  language plpgsql security definer set search_path = public as $$
begin
  if p_limit is null or p_limit < 1 or p_limit > 100
     or p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'parâmetros de claim fora da faixa' using errcode = '22023';
  end if;
  return query
  with picked as (
    select r.id from whatsapp_instance_revocations r
     where r.status = 'pending'
       and r.next_attempt_at <= now()
       and (r.locked_until is null or r.locked_until < now())
     order by r.next_attempt_at, r.created_at
     limit p_limit
     for update skip locked
  )
  update whatsapp_instance_revocations r
     set attempts = r.attempts + 1,
         locked_until = now() + make_interval(secs => p_lease_seconds),
         lock_token = gen_random_uuid()
    from picked
   where r.id = picked.id
     and r.status = 'pending'
  returning r.*;
end;
$$;

create function confirm_whatsapp_revocation(p_id uuid, p_lock_token uuid) returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  if p_lock_token is null then
    raise exception 'p_lock_token é obrigatório' using errcode = '22023';
  end if;
  update whatsapp_instance_revocations
     set status = 'confirmed', confirmed_at = now(),
         locked_until = null, lock_token = null, last_error = null
   where id = p_id and status = 'pending' and lock_token = p_lock_token;
  return found;
end;
$$;

create function fail_whatsapp_revocation(
  p_id uuid, p_lock_token uuid, p_error text, p_retry_seconds int default null
) returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  if p_lock_token is null then
    raise exception 'p_lock_token é obrigatório' using errcode = '22023';
  end if;
  update whatsapp_instance_revocations
     set last_error = left(coalesce(p_error, 'falha sem detalhe'), 500),
         locked_until = null,
         lock_token = null,
         next_attempt_at = now() + make_interval(secs =>
           coalesce(p_retry_seconds, least(3600, 60 * power(2, least(attempts, 6)))::int))
   where id = p_id and status = 'pending' and lock_token = p_lock_token;
  return found;
end;
$$;

-- ============================================================
-- 7. LID -> telefone e SAIR não resolvido (§4.6, follow-up A4)
-- ============================================================
create function learn_whatsapp_lid(
  p_business_id uuid, p_lid text, p_phone_e164 text, p_source text default 'webhook_alt'
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_phone text := canonical_phone_br(p_phone_e164);
  v_existing whatsapp_lid_map;
  v_unresolved whatsapp_unresolved_opt_outs;
begin
  if v_phone is null or p_lid is null or btrim(p_lid) = '' then return 'invalid_phone'; end if;
  -- exclusiva desde o início: register_opt_out (chamado abaixo) trava o negócio
  -- FOR UPDATE; share->update com outra sessão em share deadlockaria no upgrade
  perform 1 from businesses where id = p_business_id for update;
  if not found then return 'unknown_business'; end if;

  select * into v_existing from whatsapp_lid_map
   where business_id = p_business_id and lid = p_lid for update;
  if v_existing.lid is not null and v_existing.phone_e164 is distinct from v_phone then
    -- Conflito não sobrescreve em silêncio: descadastrar o telefone errado é
    -- pior que atrasar; fica atenção operacional até resolução.
    update whatsapp_lid_map
       set conflict_phone_e164 = v_phone, conflict_at = now(), last_seen_at = now()
     where business_id = p_business_id and lid = p_lid;
    return 'conflict';
  end if;
  if v_existing.lid is not null then
    update whatsapp_lid_map set last_seen_at = now()
     where business_id = p_business_id and lid = p_lid;
  else
    insert into whatsapp_lid_map (business_id, lid, phone_e164, source)
    values (p_business_id, p_lid, v_phone, coalesce(p_source, 'webhook_alt'));
  end if;

  -- Reprocessa SAIR não resolvido deste LID (dentro da retenção de 7 dias).
  select * into v_unresolved from whatsapp_unresolved_opt_outs
   where business_id = p_business_id and lid = p_lid and resolved_at is null
   for update;
  if v_unresolved.id is not null then
    perform register_opt_out(p_business_id, v_phone, 'whatsapp_reply');
    update whatsapp_unresolved_opt_outs
       set resolved_at = now(), resolved_phone_e164 = v_phone
     where id = v_unresolved.id;
    return 'learned_opt_out_applied';
  end if;
  return 'learned';
end;
$$;

create function record_unresolved_opt_out(
  p_business_id uuid, p_lid text, p_instance_name text default null
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_phone text;
begin
  if p_lid is null or btrim(p_lid) = '' then return 'invalid_lid'; end if;
  perform 1 from businesses where id = p_business_id for update; -- idem learn_whatsapp_lid
  if not found then return 'unknown_business'; end if;

  select phone_e164 into v_phone from whatsapp_lid_map
   where business_id = p_business_id and lid = p_lid;
  if v_phone is not null then
    perform register_opt_out(p_business_id, v_phone, 'whatsapp_reply');
    update whatsapp_unresolved_opt_outs
       set resolved_at = now(), resolved_phone_e164 = v_phone
     where business_id = p_business_id and lid = p_lid and resolved_at is null;
    return 'resolved_via_map';
  end if;

  insert into whatsapp_unresolved_opt_outs (business_id, lid, instance_name)
  values (p_business_id, p_lid, p_instance_name)
  on conflict (business_id, lid) where resolved_at is null
  do update set occurrences = whatsapp_unresolved_opt_outs.occurrences + 1,
                last_seen_at = now(),
                instance_name = coalesce(excluded.instance_name,
                                         whatsapp_unresolved_opt_outs.instance_name);
  update whatsapp_operational_counters
     set unresolved_opt_out_total = unresolved_opt_out_total + 1, updated_at = now()
   where id;
  return 'recorded';
end;
$$;

-- LID apaga com o cliente (§6.2), salvo se o opt-out do mesmo telefone continua
-- valendo (aí o mapa ainda serve para atender um SAIR futuro daquele número).
create function whatsapp_lid_map_customer_deleted() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  delete from whatsapp_lid_map lm
   where lm.business_id = old.business_id
     and lm.phone_e164 = canonical_phone_br(old.phone_e164)
     and not exists (select 1 from opt_outs o
                      where o.business_id = old.business_id
                        and canonical_phone_br(o.phone_e164) = canonical_phone_br(old.phone_e164));
  return old;
end;
$$;
create trigger customers_delete_lid_map
  after delete on customers
  for each row execute function whatsapp_lid_map_customer_deleted();

-- ============================================================
-- 8. Webhook Evolution: claim/finish/fail com fencing (§4.6)
--    Guarda provider='evolution' no corpo: nunca processa billing, e as
--    funções de billing nunca processam WhatsApp.
-- ============================================================
create function claim_webhook_event(p_external_id text, p_lease_seconds int default 120)
  returns setof webhook_events
  language plpgsql security definer set search_path = public as $$
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;
  return query
  update webhook_events e
     set attempts = e.attempts + 1,
         locked_until = now() + make_interval(secs => p_lease_seconds),
         lock_token = gen_random_uuid()
   where e.provider = 'evolution'
     and e.external_id = p_external_id
     and e.processed_at is null
     and (e.locked_until is null or e.locked_until < now())
     and (e.result is null
          or (e.result = 'pending_corroboration'
              and coalesce(e.corroborate_after, now()) <= now()))
  returning e.*;
end;
$$;

-- Obrigação do handler (E12v.4, §6.2, B-5 da auditoria da E12v.2): concluir
-- SEMPRE com p_payload_scrubbed (payload sem telefone/conteúdo). Sem ele, o
-- payload transitório fica gravado além do necessário. Critério daquela
-- fatia: scrub sempre + teste de payload limpo.
create function finish_webhook_event(
  p_id bigint,
  p_lock_token uuid,
  p_result text default 'applied',
  p_corroboration_minutes int default 15,
  p_payload_scrubbed jsonb default null
) returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  if p_lock_token is null then
    raise exception 'p_lock_token é obrigatório' using errcode = '22023';
  end if;
  if p_result is null or p_result not in
     ('applied', 'duplicate', 'ignored_stale', 'pending_corroboration') then
    raise exception 'resultado de webhook inválido' using errcode = '22023';
  end if;
  if p_result = 'pending_corroboration' then
    if p_corroboration_minutes is null or p_corroboration_minutes < 1
       or p_corroboration_minutes > 1440 then
      raise exception 'p_corroboration_minutes deve estar entre 1 e 1440' using errcode = '22023';
    end if;
    update webhook_events
       set result = 'pending_corroboration',
           corroborate_after = now() + make_interval(mins => p_corroboration_minutes),
           payload = coalesce(p_payload_scrubbed, payload),
           error = null, locked_until = null, lock_token = null
     where id = p_id and provider = 'evolution'
       and processed_at is null and lock_token = p_lock_token;
    return found;
  end if;
  update webhook_events
     set processed_at = now(), result = p_result, corroborate_after = null,
         payload = coalesce(p_payload_scrubbed, payload),
         error = null, locked_until = null, lock_token = null
   where id = p_id and provider = 'evolution'
     and processed_at is null and lock_token = p_lock_token;
  return found;
end;
$$;

create function fail_webhook_event(p_id bigint, p_lock_token uuid, p_error text)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  if p_lock_token is null then
    raise exception 'p_lock_token é obrigatório' using errcode = '22023';
  end if;
  update webhook_events
     set error = left(coalesce(p_error, 'falha sem detalhe'), 500),
         locked_until = null, lock_token = null
   where id = p_id and provider = 'evolution'
     and processed_at is null and lock_token = p_lock_token;
  return found;
end;
$$;

-- ============================================================
-- 9. Purga: revogação garantida antes de apagar a conexão (§5.5/A3/A5)
--    e expurgo operacional com retenções parametrizadas (D-13/D-14)
-- ============================================================
create or replace function purge_deleted_accounts(p_max_accounts int default 100)
  returns table (
    accounts_purged int,
    customers_deleted bigint,
    appointments_deleted bigint,
    messages_deleted bigint,
    click_events_deleted bigint,
    imports_deleted bigint,
    snapshots_deleted bigint,
    templates_deleted bigint,
    connections_deleted bigint
  )
  language plpgsql security definer set search_path = public as $$
declare
  target uuid;
  n bigint;
  v_accounts int := 0;
  v_customers bigint := 0;
  v_appointments bigint := 0;
  v_messages bigint := 0;
  v_clicks bigint := 0;
  v_imports bigint := 0;
  v_snapshots bigint := 0;
  v_templates bigint := 0;
  v_connections bigint := 0;
begin
  if p_max_accounts is null or p_max_accounts < 1 or p_max_accounts > 1000 then
    raise exception 'p_max_accounts deve estar entre 1 e 1000' using errcode = '22023';
  end if;

  for target in
    select id from businesses
     where deleted_at < now() - interval '30 days' and purged_at is null
     order by deleted_at, id
     limit p_max_accounts
  loop
    delete from click_events where business_id = target;
    get diagnostics n = row_count; v_clicks := v_clicks + n;

    delete from messages where business_id = target;
    get diagnostics n = row_count; v_messages := v_messages + n;

    delete from appointments where business_id = target;
    get diagnostics n = row_count; v_appointments := v_appointments + n;

    delete from customers where business_id = target;
    get diagnostics n = row_count; v_customers := v_customers + n;

    delete from csv_imports where business_id = target;
    get diagnostics n = row_count; v_imports := v_imports + n;

    delete from review_snapshots where business_id = target;
    get diagnostics n = row_count; v_snapshots := v_snapshots + n;

    delete from templates where business_id = target;
    get diagnostics n = row_count; v_templates := v_templates + n;

    -- E12v: a identidade da instância sobrevive à purga como tombstone sem PII;
    -- coorte sai (não conta no teto, follow-up A5); mapa de LID e SAIR não
    -- resolvido apagam com os dados pessoais.
    insert into whatsapp_instance_revocations (instance_name, business_id, token_secret_id, reason)
    select wc.instance_id, target, wc.instance_token_secret_id, 'account_deleted'
      from whatsapp_connections wc
     where wc.business_id = target and wc.provider = 'evolution'
    on conflict (instance_name) do nothing;
    update whatsapp_instance_revocations set business_id = null where business_id = target;
    delete from whatsapp_lid_map where business_id = target;
    delete from whatsapp_unresolved_opt_outs where business_id = target;
    delete from whatsapp_cohort where business_id = target;

    delete from whatsapp_connections where business_id = target;
    get diagnostics n = row_count; v_connections := v_connections + n;

    update businesses
       set name = 'Conta excluída',
           city = null,
           state = null,
           phone_e164 = null,
           owner_whatsapp_e164 = null,
           google_place_id = null,
           google_place_name = null,
           google_address = null,
           review_url = null,
           purged_at = now()
     where id = target;

    v_accounts := v_accounts + 1;
  end loop;

  return query select v_accounts, v_customers, v_appointments, v_messages, v_clicks,
                      v_imports, v_snapshots, v_templates, v_connections;
end;
$$;

create function purge_whatsapp_operational_data(
  p_tombstone_days int default 60,
  p_unresolved_days int default 7,
  p_webhook_pending_days int default 7
) returns table (
  revocations_deleted bigint,
  unresolved_deleted bigint,
  webhook_events_deleted bigint
)
  language plpgsql security definer set search_path = public as $$
declare
  v_revocations bigint;
  v_unresolved bigint;
  v_events bigint;
begin
  -- Tombstone sempre acima da idade máxima de um backup restaurável (~35 dias).
  if p_tombstone_days is null or p_tombstone_days < 36 or p_tombstone_days > 3650
     or p_unresolved_days is null or p_unresolved_days < 1 or p_unresolved_days > 365
     or p_webhook_pending_days is null or p_webhook_pending_days < 1
     or p_webhook_pending_days > 365 then
    raise exception 'retenções fora da faixa (tombstone mínimo de 36 dias)' using errcode = '22023';
  end if;
  delete from whatsapp_instance_revocations
   where status = 'confirmed'
     and confirmed_at < now() - make_interval(days => p_tombstone_days);
  get diagnostics v_revocations = row_count;
  delete from whatsapp_unresolved_opt_outs
   where last_seen_at < now() - make_interval(days => p_unresolved_days);
  get diagnostics v_unresolved = row_count;
  delete from webhook_events
   where provider = 'evolution' and processed_at is null
     and created_at < now() - make_interval(days => p_webhook_pending_days);
  get diagnostics v_events = row_count;
  return query select v_revocations, v_unresolved, v_events;
end;
$$;

-- ============================================================
-- 10. Grants: só service_role executa (padrão do repo)
-- ============================================================
revoke all on function credit_ledger_apply() from public, anon, authenticated, service_role;
revoke all on function whatsapp_lid_map_customer_deleted() from public, anon, authenticated, service_role;
revoke all on function release_or_compensate_internal(uuid, text, int, boolean, boolean)
  from public, anon, authenticated, service_role;

revoke all on function credit_grant_eligible(credit_grants, subscriptions) from public, anon, authenticated;
revoke all on function available_pack_credits(uuid) from public, anon, authenticated;
revoke all on function available_pack_and_compensation_credits(uuid) from public, anon, authenticated;
revoke all on function reserve_credit(uuid) from public, anon, authenticated;
revoke all on function release_or_compensate(uuid, text, int, boolean) from public, anon, authenticated;
revoke all on function release_credit(uuid) from public, anon, authenticated;
revoke all on function fail_sent_message_and_release(uuid, text, text, int, boolean) from public, anon, authenticated;
revoke all on function claim_due_messages(int) from public, anon, authenticated;
revoke all on function claim_message(uuid, uuid, boolean) from public, anon, authenticated;
revoke all on function register_opt_out(uuid, text, opt_out_source_t) from public, anon, authenticated;
revoke all on function try_begin_send(uuid, int, text, bigint, int, int, int, int) from public, anon, authenticated;
revoke all on function begin_whatsapp_connect(uuid, text, uuid, text) from public, anon, authenticated;
revoke all on function disconnect_whatsapp(uuid, text) from public, anon, authenticated;
revoke all on function apply_whatsapp_connection_event(text, bigint, wa_status_t, text, text, timestamptz)
  from public, anon, authenticated;
revoke all on function enable_whatsapp_cohort(uuid, int, text, text) from public, anon, authenticated;
revoke all on function set_whatsapp_cohort_cap(int, text) from public, anon, authenticated;
revoke all on function disable_whatsapp_cohort(uuid) from public, anon, authenticated;
revoke all on function claim_whatsapp_revocations(int, int) from public, anon, authenticated;
revoke all on function confirm_whatsapp_revocation(uuid, uuid) from public, anon, authenticated;
revoke all on function fail_whatsapp_revocation(uuid, uuid, text, int) from public, anon, authenticated;
revoke all on function learn_whatsapp_lid(uuid, text, text, text) from public, anon, authenticated;
revoke all on function record_unresolved_opt_out(uuid, text, text) from public, anon, authenticated;
revoke all on function claim_webhook_event(text, int) from public, anon, authenticated;
revoke all on function finish_webhook_event(bigint, uuid, text, int, jsonb) from public, anon, authenticated;
revoke all on function fail_webhook_event(bigint, uuid, text) from public, anon, authenticated;
revoke all on function purge_deleted_accounts(int) from public, anon, authenticated;
revoke all on function purge_whatsapp_operational_data(int, int, int) from public, anon, authenticated;

grant execute on function credit_grant_eligible(credit_grants, subscriptions) to service_role;
grant execute on function available_pack_credits(uuid) to service_role;
grant execute on function available_pack_and_compensation_credits(uuid) to service_role;
grant execute on function reserve_credit(uuid) to service_role;
grant execute on function release_or_compensate(uuid, text, int, boolean) to service_role;
grant execute on function release_credit(uuid) to service_role;
grant execute on function fail_sent_message_and_release(uuid, text, text, int, boolean) to service_role;
grant execute on function claim_due_messages(int) to service_role;
grant execute on function claim_message(uuid, uuid, boolean) to service_role;
grant execute on function register_opt_out(uuid, text, opt_out_source_t) to service_role;
grant execute on function try_begin_send(uuid, int, text, bigint, int, int, int, int) to service_role;
grant execute on function begin_whatsapp_connect(uuid, text, uuid, text) to service_role;
grant execute on function disconnect_whatsapp(uuid, text) to service_role;
grant execute on function apply_whatsapp_connection_event(text, bigint, wa_status_t, text, text, timestamptz) to service_role;
grant execute on function enable_whatsapp_cohort(uuid, int, text, text) to service_role;
grant execute on function set_whatsapp_cohort_cap(int, text) to service_role;
grant execute on function disable_whatsapp_cohort(uuid) to service_role;
grant execute on function claim_whatsapp_revocations(int, int) to service_role;
grant execute on function confirm_whatsapp_revocation(uuid, uuid) to service_role;
grant execute on function fail_whatsapp_revocation(uuid, uuid, text, int) to service_role;
grant execute on function learn_whatsapp_lid(uuid, text, text, text) to service_role;
grant execute on function record_unresolved_opt_out(uuid, text, text) to service_role;
grant execute on function claim_webhook_event(text, int) to service_role;
grant execute on function finish_webhook_event(bigint, uuid, text, int, jsonb) to service_role;
grant execute on function fail_webhook_event(bigint, uuid, text) to service_role;
grant execute on function purge_deleted_accounts(int) to service_role;
grant execute on function purge_whatsapp_operational_data(int, int, int) to service_role;
