-- Anota.Ai — motor de consumo de créditos (PR B, parte 2)
--
-- 1. Ledger: "no máximo um consumo em aberto por mensagem" passa a ser regra do trigger (os índices
--    únicos de consumo/estorno por concessão impediam reenviar depois de um estorno). Continua só de
--    inclusão: estornos ficam no histórico, um por lançamento.
-- 2. Revogação/expiração com saldo 0: encerra uma concessão já toda consumida, para que estornos
--    posteriores não a reabram. Estorno também é recusado em concessão vencida por data.
-- 3. Trial: 10 créditos válidos até trial_ends_at (signup + backfill idempotente).
-- 4. Funções do servidor: available_credits, reserve_credit (transacional e idempotente),
--    release_credit (só devolve para concessão aberta e vigente).
-- 5. Fila: paused_quota é reavaliada como paused_billing.

-- ============================================================
-- 1 e 2. Ledger
-- ============================================================
drop index credit_ledger_consume_uq;
drop index credit_ledger_refund_uq;
create index credit_ledger_open_idx on credit_ledger (message_id, grant_id) where entry_type in ('consume', 'refund');

alter table credit_ledger drop constraint credit_ledger_check;
alter table credit_ledger add constraint credit_ledger_amount_sign check (
  (entry_type in ('grant', 'refund') and amount > 0) or
  (entry_type = 'consume' and amount < 0) or
  (entry_type in ('expire', 'revoke') and amount <= 0)
);

create or replace function credit_ledger_apply() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  g credit_grants;
  consumed int;
  refunded int;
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
  if new.entry_type in ('consume', 'refund') and new.message_id is null then
    raise exception 'consumo e estorno exigem message_id' using errcode = '23514';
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
  if closed then
    raise exception 'concessão encerrada (expirada ou revogada)' using errcode = '23514';
  end if;

  if new.entry_type = 'consume' then
    if now() < g.valid_from or now() >= g.expires_at then
      raise exception 'concessão fora da validade' using errcode = '23514';
    end if;
    select coalesce(-sum(amount), 0) into open_total
      from credit_ledger where message_id = new.message_id and entry_type in ('consume', 'refund');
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
           coalesce(sum(amount) filter (where entry_type = 'refund'), 0)
      into consumed, refunded
      from credit_ledger where grant_id = new.grant_id and message_id = new.message_id;
    if new.amount + refunded > consumed then
      raise exception 'estorno maior que o consumo da mensagem' using errcode = '23514';
    end if;
  end if;
  update credit_grants set remaining = remaining + new.amount where id = new.grant_id;
  return new;
end;
$$;

-- ============================================================
-- 3. Trial: 10 créditos até trial_ends_at (mantém o catálogo: TRIAL em @anota/shared)
-- ============================================================
create or replace function create_trial_subscription() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  ends timestamptz := now() + interval '7 days';
begin
  insert into subscriptions (business_id, status, trial_ends_at)
  values (new.id, 'trialing', ends);
  insert into credit_grants (business_id, source, quantity, period_start, valid_from, expires_at)
  values (new.id, 'trial', 10, now(), now(), ends);
  return new;
end;
$$;

-- Backfill idempotente: trials em andamento sem concessão
insert into credit_grants (business_id, source, quantity, period_start, valid_from, expires_at)
select s.business_id, 'trial', 10, s.trial_ends_at - interval '7 days', s.trial_ends_at - interval '7 days', s.trial_ends_at
  from subscriptions s
 where s.status = 'trialing'
   and s.trial_ends_at > now()
   and not exists (select 1 from credit_grants g where g.business_id = s.business_id and g.source = 'trial');

-- ============================================================
-- 4. Funções do servidor
-- ============================================================
-- Concessão utilizável: aberta (sem expire/revoke), vigente e com saldo
create function credit_grant_usable(g credit_grants) returns boolean
  language sql stable set search_path = public as $$
  select g.remaining > 0
     and now() >= g.valid_from and now() < g.expires_at
     and not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type in ('expire', 'revoke'))
$$;

create function available_credits(p_business_id uuid) returns int
  language sql stable security definer set search_path = public as $$
  select coalesce(sum(g.remaining), 0)::int
    from credit_grants g
   where g.business_id = p_business_id and credit_grant_usable(g)
$$;

-- Reserva 1 crédito para a mensagem. Resultado:
--   reserved | already_reserved (idempotente) | test (mensagem de teste não consome)
--   ineligible (assinatura) | no_credit
create function reserve_credit(p_message_id uuid) returns text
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

  -- serializa reservas do negócio (cron x "Disparar agora")
  select * into s from subscriptions where business_id = m.business_id for update;
  if not found then return 'ineligible'; end if;

  select coalesce(-sum(amount), 0) into open_total
    from credit_ledger where message_id = p_message_id and entry_type in ('consume', 'refund');
  if open_total > 0 then return 'already_reserved'; end if;

  if not (s.status in ('active', 'past_due') or (s.status = 'trialing' and s.trial_ends_at > now())) then
    return 'ineligible';
  end if;

  -- cota do ciclo/trial antes dos pacotes; dentro de cada grupo, a que vence antes
  select g.id into chosen
    from credit_grants g
   where g.business_id = m.business_id and credit_grant_usable(g)
   order by (g.source in ('trial', 'plan_cycle')) desc, g.expires_at, g.created_at
   limit 1
   for update of g;
  if chosen is null then return 'no_credit'; end if;

  insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (m.business_id, chosen, 'consume', -1, p_message_id);
  return 'reserved';
end;
$$;

-- Devolve o consumo em aberto da mensagem. Só usar quando o envio NÃO foi aceito (falha confirmada).
-- Resultado: released | lost (concessão encerrada ou vencida: o crédito não volta) | none
create function release_credit(p_message_id uuid) returns text
  language plpgsql security definer set search_path = public as $$
declare
  m messages;
  r record;
  result text := 'none';
begin
  select * into m from messages where id = p_message_id;
  if not found then return 'none'; end if;
  perform 1 from subscriptions where business_id = m.business_id for update;

  for r in
    select l.grant_id, -sum(l.amount)::int as open_amount
      from credit_ledger l
     where l.message_id = p_message_id and l.entry_type in ('consume', 'refund')
     group by l.grant_id
    having -sum(l.amount) > 0
  loop
    if exists (select 1 from credit_ledger x where x.grant_id = r.grant_id and x.entry_type in ('expire', 'revoke'))
       or (select expires_at from credit_grants where id = r.grant_id) <= now() then
      if result = 'none' then result := 'lost'; end if;
    else
      insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
      values (m.business_id, r.grant_id, 'refund', r.open_amount, p_message_id);
      result := 'released';
    end if;
  end loop;
  return result;
end;
$$;

revoke all on function credit_grant_usable(credit_grants) from public, anon, authenticated;
revoke all on function available_credits(uuid) from public, anon, authenticated;
revoke all on function reserve_credit(uuid) from public, anon, authenticated;
revoke all on function release_credit(uuid) from public, anon, authenticated;
grant execute on function credit_grant_usable(credit_grants) to service_role;
grant execute on function available_credits(uuid) to service_role;
grant execute on function reserve_credit(uuid) to service_role;
grant execute on function release_credit(uuid) to service_role;

-- ============================================================
-- 5. Fila: paused_quota volta a ser avaliada (mesmo tratamento de paused_billing)
-- ============================================================
create or replace function claim_due_messages(p_limit int default 50)
  returns setof messages
  language plpgsql security definer set search_path = public as $$
begin
  update messages
     set status = 'failed',
         failed_reason = 'Envio interrompido. Confira no WhatsApp e use "Disparar agora" se não chegou.'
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
  ),
  picked as (
    select m.id
    from messages m
    join ranked r on r.id = m.id
    where r.rn = 1
      and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
      and m.scheduled_for <= now()
      and not m.is_test
    order by m.scheduled_for
    limit p_limit
    for update of m skip locked
  )
  update messages m
     set status = 'sending',
         claimed_at = now()
    from picked
   where m.id = picked.id
     and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
  returning m.*;
end;
$$;

create or replace function claim_message(p_message_id uuid, p_business_id uuid)
  returns setof messages
  language sql security definer set search_path = public as $$
  update messages
     set status = 'sending',
         claimed_at = now(),
         attempts = 0,
         scheduled_for = now(),
         failed_reason = null
   where id = p_message_id
     and business_id = p_business_id
     and status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota', 'failed', 'skipped_quota')
  returning *
$$;
