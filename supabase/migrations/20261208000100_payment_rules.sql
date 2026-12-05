-- Anota.Ai — regras financeiras no banco (C2, parte 2)
--
-- 1. plan_credits / plan_offer: fonte central de cotas e preços (espelho do catálogo em @anota/shared;
--    um teste de integração compara os dois e falha se divergirem).
-- 2. subscriptions: grace_until (tolerância de past_due) e pending_plan (downgrade agendado);
--    billing_provider passa a ter padrão 'asaas' para NOVAS linhas (linhas existentes não mudam).
-- 3. apply_payment_event: aplica um evento de pagamento já normalizado (provedor → C3), numa transação,
--    com validação, idempotência e proteção contra eventos fora de ordem.
-- 4. reserve_credit: past_due só reserva até grace_until.
-- Sem webhook, checkout ou jobs: isso é C3/C4.

-- ============================================================
-- 1. Catálogo no banco
-- ============================================================
-- Créditos por ciclo (ou do trial). Planos antigos (monthly, annual): null — sem novas concessões.
create function plan_credits(p_plan text) returns int
  language sql immutable set search_path = public as $$
  select case p_plan
    when 'essencial' then 20
    when 'profissional' then 50
    when 'trial' then 10
  end
$$;

-- Oferta vendável: preço mensal e pacote adicional. Planos antigos não retornam linha.
create function plan_offer(p_plan plan_t)
  returns table (credits int, price_cents int, pack_credits int, pack_price_cents int)
  language sql immutable set search_path = public as $$
  select plan_credits(p_plan::text), o.price_cents, o.pack_credits, o.pack_price_cents
    from (values ('essencial', 2990, 5, 800), ('profissional', 5990, 10, 1000))
         as o(plan, price_cents, pack_credits, pack_price_cents)
   where o.plan = p_plan::text
$$;

-- Trial passa a ler a cota central
create or replace function create_trial_subscription() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  ends timestamptz := now() + interval '7 days';
begin
  insert into subscriptions (business_id, status, trial_ends_at)
  values (new.id, 'trialing', ends);
  insert into credit_grants (business_id, source, quantity, period_start, valid_from, expires_at)
  values (new.id, 'trial', plan_credits('trial'), now(), now(), ends);
  return new;
end;
$$;

-- ============================================================
-- 2. subscriptions
-- ============================================================
alter table subscriptions add column grace_until timestamptz;
alter table subscriptions add column pending_plan plan_t;
alter table subscriptions add constraint subscriptions_pending_plan_sellable
  check (pending_plan is null or pending_plan in ('essencial', 'profissional'));
-- Só o padrão muda: ALTER ... SET DEFAULT não reescreve linhas existentes (registros históricos
-- continuam com o provedor gravado). Nenhum UPDATE em billing_provider nesta migração.
alter table subscriptions alter column billing_provider set default 'asaas';

-- ============================================================
-- 3. apply_payment_event
-- ============================================================
-- Evento normalizado (o mapeamento do provedor fica no webhook, C3):
--   p_event: 'confirmed' (pago) | 'overdue' (vencido) | 'refunded' (estornado) | 'canceled' (removido)
-- Resultado (texto):
--   applied            efeito aplicado
--   duplicate          já estava nesse estado (evento repetido, mesmo com outro id de evento)
--   ignored_stale      evento atrasado que regrediria o estado (ex.: confirmed depois de refunded)
--   rejected_<motivo>  dados inconsistentes: NADA é gravado (unknown_business, plan, amount, credits,
--                      period, subscription, provider, mismatch)
--   reconcile_<motivo> gravado, mas precisa de conferência humana (duplicate_cycle,
--                      refund_without_confirmation, canceled_subscription, paid_payment_canceled)
--
-- Transições de payments.status aceitas:
--   (novo) → pending → overdue → paid → refunded
--   pending/overdue → canceled
--   (novo)/pending/overdue → refunded   (estorno antes da confirmação: registra; confirmed posterior é ignorado)
-- Estados finais: refunded e canceled não voltam. paid só vai para refunded.
create function apply_payment_event(
  p_provider text,
  p_event text,
  p_provider_payment_id text,
  p_business_id uuid,
  p_kind payment_kind_t,
  p_plan plan_t,
  p_amount_cents int,
  p_credits int default null,
  p_period_start timestamptz default null,
  p_period_end timestamptz default null,
  p_provider_subscription_id text default null,
  p_occurred_at timestamptz default null
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  pay payments;
  offer record;
  g credit_grants;
  granted uuid;
  was_paid boolean;
  happened_at timestamptz := least(coalesce(p_occurred_at, now()), now());
begin
  if p_event is null or p_event not in ('confirmed', 'overdue', 'refunded', 'canceled') then
    raise exception 'evento inválido: %', p_event using errcode = '22023';
  end if;
  if coalesce(btrim(p_provider), '') = '' or coalesce(btrim(p_provider_payment_id), '') = ''
     or p_business_id is null or p_kind is null or p_plan is null or p_amount_cents is null then
    raise exception 'argumentos obrigatórios ausentes' using errcode = '22023';
  end if;

  -- Serializa por negócio: mesmo lock de reserve_credit e de outros eventos do negócio.
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'rejected_unknown_business'; end if;
  -- Provedor: assinatura já vinculada a um provedor não aceita evento de outro.
  if s.billing_provider <> p_provider and (s.provider_customer_id is not null or s.provider_subscription_id is not null) then
    return 'rejected_provider';
  end if;

  -- Validação contra o catálogo (antes de qualquer escrita)
  select * into offer from plan_offer(p_plan);
  if not found then return 'rejected_plan'; end if; -- plano antigo ou desconhecido
  if p_kind = 'subscription' then
    if p_amount_cents <> offer.price_cents then return 'rejected_amount'; end if;
    if p_credits is not null then return 'rejected_credits'; end if;
    if p_period_start is null or p_period_end is null or p_period_end <> p_period_start + interval '1 month' then
      return 'rejected_period';
    end if;
    if coalesce(btrim(p_provider_subscription_id), '') = ''
       or (s.provider_subscription_id is not null and s.provider_subscription_id <> p_provider_subscription_id) then
      return 'rejected_subscription';
    end if;
  else
    if p_credits is distinct from offer.pack_credits or p_amount_cents <> offer.pack_price_cents then
      return 'rejected_amount';
    end if;
    if p_period_start is not null or p_period_end is not null or p_provider_subscription_id is not null then
      return 'rejected_period';
    end if;
  end if;

  -- Registro do pagamento (único por provedor + id) e trava da linha
  insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, period_start, period_end)
  values (p_business_id, p_provider, p_provider_payment_id, p_kind, p_plan, p_credits, p_amount_cents, 'pending', p_period_start, p_period_end)
  on conflict (provider, provider_payment_id) do nothing;
  select * into pay from payments where provider = p_provider and provider_payment_id = p_provider_payment_id for update;

  -- O mesmo pagamento nunca muda de negócio, tipo, plano, valor ou ciclo
  if pay.business_id <> p_business_id or pay.kind <> p_kind or pay.plan <> p_plan or pay.amount_cents <> p_amount_cents
     or pay.credits is distinct from p_credits
     or pay.period_start is distinct from p_period_start or pay.period_end is distinct from p_period_end then
    return 'rejected_mismatch';
  end if;

  -- ---------------------------------------------------------------- confirmed
  if p_event = 'confirmed' then
    if pay.status = 'paid' then return 'duplicate'; end if;
    if pay.status in ('refunded', 'canceled') then return 'ignored_stale'; end if;
    update payments set status = 'paid', paid_at = happened_at, updated_at = now() where id = pay.id;

    if p_kind = 'pack' then
      insert into credit_grants (business_id, source, plan, payment_id, quantity, valid_from, expires_at)
      values (p_business_id, 'pack', p_plan, pay.id, p_credits, happened_at, happened_at + interval '30 days')
      on conflict (payment_id) where payment_id is not null do nothing;
      return 'applied';
    end if;

    -- Cota do ciclo pago: válida só dentro do próprio ciclo (não acumula, não vale para outro ciclo)
    insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
    values (p_business_id, 'plan_cycle', p_plan, pay.id, plan_credits(p_plan::text), p_period_start, p_period_start, p_period_end)
    on conflict (business_id, period_start) where source = 'plan_cycle' do nothing
    returning id into granted;

    if s.status = 'canceled' then
      return 'reconcile_canceled_subscription';
    end if;
    -- Estado da assinatura só avança: pagamento atrasado de ciclo anterior não regride o ciclo vigente.
    if s.current_period_start is null or p_period_start >= s.current_period_start then
      update subscriptions
         set status = 'active',
             plan = p_plan,
             current_period_start = p_period_start,
             current_period_end = p_period_end,
             grace_until = null,
             pending_plan = case when pending_plan = p_plan then null else pending_plan end,
             billing_provider = p_provider,
             provider_subscription_id = p_provider_subscription_id,
             updated_at = now()
       where business_id = p_business_id;
    end if;
    if granted is null then return 'reconcile_duplicate_cycle'; end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- overdue
  if p_event = 'overdue' then
    if pay.status = 'overdue' then return 'duplicate'; end if;
    if pay.status in ('paid', 'refunded', 'canceled') then return 'ignored_stale'; end if;
    update payments set status = 'overdue', updated_at = now() where id = pay.id;
    -- Inadimplência: só a assinatura ativa, e só por ciclo igual ou posterior ao vigente.
    -- Tolerância de 7 dias contada do vencimento (início do ciclo); não concede cota nova.
    if p_kind = 'subscription' and s.status in ('active', 'past_due')
       and (s.current_period_start is null or p_period_start >= s.current_period_start) then
      update subscriptions
         set status = 'past_due',
             grace_until = least(coalesce(grace_until, 'infinity'), p_period_start + interval '7 days'),
             updated_at = now()
       where business_id = p_business_id;
    end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- refunded
  if p_event = 'refunded' then
    if pay.status = 'refunded' then return 'duplicate'; end if;
    was_paid := pay.status = 'paid';
    update payments set status = 'refunded', updated_at = now() where id = pay.id;
    if not was_paid then return 'reconcile_refund_without_confirmation'; end if;
    -- Revoga o saldo restante da concessão do pagamento; o já consumido não volta.
    -- Saldo 0 também revoga (valor 0), encerrando a concessão para estornos de mensagem posteriores.
    select * into g from credit_grants where payment_id = pay.id;
    if found and not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type in ('expire', 'revoke')) then
      insert into credit_ledger (business_id, grant_id, entry_type, amount)
      values (p_business_id, g.id, 'revoke', -g.remaining);
    end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- canceled
  if pay.status = 'canceled' then return 'duplicate'; end if;
  if pay.status = 'refunded' then return 'ignored_stale'; end if;
  if pay.status = 'paid' then return 'reconcile_paid_payment_canceled'; end if;
  update payments set status = 'canceled', updated_at = now() where id = pay.id;
  return 'applied';
end;
$$;

-- ============================================================
-- 4. reserve_credit: past_due reserva só dentro da tolerância
-- ============================================================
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

  -- serializa reservas do negócio (cron x "Disparar agora" x eventos de pagamento)
  select * into s from subscriptions where business_id = m.business_id for update;
  if not found then return 'ineligible'; end if;

  select coalesce(-sum(amount), 0) into open_total
    from credit_ledger where message_id = p_message_id and entry_type in ('consume', 'refund');
  if open_total > 0 then return 'already_reserved'; end if;

  if not (
    s.status = 'active'
    or (s.status = 'trialing' and s.trial_ends_at > now())
    or (s.status = 'past_due' and coalesce(s.grace_until > now(), false)) -- tolerância; sem grace_until não reserva
  ) then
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

-- ============================================================
-- Permissões (funções novas nascem executáveis por PUBLIC: revogar)
-- ============================================================
revoke all on function plan_credits(text) from public, anon, authenticated;
revoke all on function plan_offer(plan_t) from public, anon, authenticated;
revoke all on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, timestamptz, timestamptz, text, timestamptz)
  from public, anon, authenticated;
grant execute on function plan_credits(text) to service_role;
grant execute on function plan_offer(plan_t) to service_role;
grant execute on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, timestamptz, timestamptz, text, timestamptz)
  to service_role;
