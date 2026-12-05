-- Anota.Ai — ciclos pelas datas reais de vencimento e plano inesperado (C2, correção)
--
-- Substitui apply_payment_event (assinatura nova; a anterior é removida):
-- 1. Ciclo = datas civis de vencimento ("YYYY-MM-DD") da recorrência no provedor:
--      p_due_date       vencimento desta cobrança  = início do ciclo (incluído)
--      p_next_due_date  vencimento da próxima       = fim do ciclo (excluído)
--    Convertidas para timestamptz em America/Sao_Paulo com `timestamp AT TIME ZONE`, que não depende do
--    TimeZone da sessão. Não há soma presumida de "1 mês".
-- 2. Coerência com a recorrência mensal:
--    - p_next_due_date cai no mês civil seguinte ao de p_due_date (um passo mensal);
--    - sem sobreposição com ciclos já registrados do negócio (qualquer status);
--    - sem lacuna menor que um passo mensal entre ciclos vizinhos (lacuna de um mês ou mais pode ser
--      cobrança cujo evento ainda não chegou, ou não paga, e é aceita).
--    LIMITAÇÃO: o dia exato do próximo vencimento em meses curtos (vencimentos nos dias 29–31) depende
--    da regra do Asaas, que a documentação não descreve. O banco não inventa essa regra: valida o passo
--    mensal e a continuidade, e usa as datas informadas pelo provedor.
-- 3. Plano inesperado: assinatura confirmada com plano diferente do atual e do pending_plan →
--    reconcile_unexpected_plan (pagamento registrado, sem crédito e sem mudar a assinatura).

drop function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, timestamptz, timestamptz, text, timestamptz);

-- Índice do mês civil (ano*12 + mês) de um instante, em America/Sao_Paulo
create function sp_month_index(p_ts timestamptz) returns int
  language sql immutable set search_path = public as $$
  select (extract(year from p_ts at time zone 'America/Sao_Paulo') * 12
        + extract(month from p_ts at time zone 'America/Sao_Paulo'))::int
$$;

-- Meia-noite de uma data civil em America/Sao_Paulo (independe do TimeZone da sessão)
create function sp_midnight(p_date date) returns timestamptz
  language sql immutable set search_path = public as $$
  select p_date::timestamp at time zone 'America/Sao_Paulo'
$$;

create function apply_payment_event(
  p_provider text,
  p_event text,
  p_provider_payment_id text,
  p_business_id uuid,
  p_kind payment_kind_t,
  p_plan plan_t,
  p_amount_cents int,
  p_credits int default null,
  p_due_date date default null,
  p_next_due_date date default null,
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
  expected_plan boolean;
  v_start timestamptz;
  v_end timestamptz;
  prev_end timestamptz;
  next_start timestamptz;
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
    if coalesce(btrim(p_provider_subscription_id), '') = ''
       or (s.provider_subscription_id is not null and s.provider_subscription_id <> p_provider_subscription_id) then
      return 'rejected_subscription';
    end if;

    -- Ciclo pelas datas reais de vencimento
    if p_due_date is null or p_next_due_date is null or p_next_due_date <= p_due_date
       or (extract(year from p_next_due_date) * 12 + extract(month from p_next_due_date))
          - (extract(year from p_due_date) * 12 + extract(month from p_due_date)) <> 1 then
      return 'rejected_period';
    end if;
    v_start := sp_midnight(p_due_date);
    v_end := sp_midnight(p_next_due_date);

    -- Continuidade com os ciclos já registrados do negócio (outros pagamentos de assinatura)
    if exists (select 1 from payments
                where business_id = p_business_id and kind = 'subscription' and provider_payment_id <> p_provider_payment_id
                  and period_start = v_start and period_end <> v_end) then
      return 'rejected_cycle_overlap'; -- mesmo início, fim diferente
    end if;
    select period_end into prev_end from payments
     where business_id = p_business_id and kind = 'subscription' and provider_payment_id <> p_provider_payment_id
       and period_start < v_start
     order by period_start desc limit 1;
    select period_start into next_start from payments
     where business_id = p_business_id and kind = 'subscription' and provider_payment_id <> p_provider_payment_id
       and period_start > v_start
     order by period_start limit 1;
    if prev_end > v_start or v_end > next_start then
      return 'rejected_cycle_overlap';
    end if;
    if (prev_end < v_start and sp_month_index(prev_end) = sp_month_index(v_start))
       or (v_end < next_start and sp_month_index(v_end) = sp_month_index(next_start)) then
      return 'rejected_cycle_gap'; -- lacuna menor que um passo mensal: datas incoerentes
    end if;
  else
    if p_credits is distinct from offer.pack_credits or p_amount_cents <> offer.pack_price_cents then
      return 'rejected_amount';
    end if;
    if p_due_date is not null or p_next_due_date is not null or p_provider_subscription_id is not null then
      return 'rejected_period';
    end if;
  end if;

  -- Registro do pagamento (único por provedor + id) e trava da linha
  insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, period_start, period_end)
  values (p_business_id, p_provider, p_provider_payment_id, p_kind, p_plan, p_credits, p_amount_cents, 'pending', v_start, v_end)
  on conflict (provider, provider_payment_id) do nothing;
  select * into pay from payments where provider = p_provider and provider_payment_id = p_provider_payment_id for update;

  -- O mesmo pagamento nunca muda de negócio, tipo, plano, valor ou ciclo
  if pay.business_id <> p_business_id or pay.kind <> p_kind or pay.plan <> p_plan or pay.amount_cents <> p_amount_cents
     or pay.credits is distinct from p_credits
     or pay.period_start is distinct from v_start or pay.period_end is distinct from v_end then
    return 'rejected_mismatch';
  end if;

  -- Plano esperado: o atual ou o pending_plan registrado antes (pela ação de assinar/trocar de plano, C4)
  -- (IS NOT DISTINCT FROM: plan/pending_plan nulos não podem tornar o resultado nulo)
  expected_plan := p_kind = 'pack' or p_plan is not distinct from s.plan or p_plan is not distinct from s.pending_plan;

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

    -- Plano inesperado: dinheiro registrado, nenhum crédito, assinatura intacta.
    if not expected_plan then return 'reconcile_unexpected_plan'; end if;

    -- Cota do ciclo pago: válida só dentro do próprio ciclo (não acumula, não vale para outro ciclo)
    insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
    values (p_business_id, 'plan_cycle', p_plan, pay.id, plan_credits(p_plan::text), v_start, v_start, v_end)
    on conflict (business_id, period_start) where source = 'plan_cycle' do nothing
    returning id into granted;

    if s.status = 'canceled' then
      return 'reconcile_canceled_subscription';
    end if;
    -- Estado da assinatura só avança: pagamento atrasado de ciclo anterior não regride o ciclo vigente.
    if s.current_period_start is null or v_start >= s.current_period_start then
      update subscriptions
         set status = 'active',
             plan = p_plan,
             current_period_start = v_start,
             current_period_end = v_end,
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
    if p_kind = 'subscription' and not expected_plan then return 'reconcile_unexpected_plan'; end if;
    -- Inadimplência: só a assinatura ativa, e só por ciclo igual ou posterior ao vigente.
    -- Tolerância de 7 dias a partir do vencimento (data civil em America/Sao_Paulo); não concede cota.
    if p_kind = 'subscription' and s.status in ('active', 'past_due')
       and (s.current_period_start is null or v_start >= s.current_period_start) then
      update subscriptions
         set status = 'past_due',
             grace_until = least(coalesce(grace_until, 'infinity'), sp_midnight(p_due_date + 7)),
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

revoke all on function sp_month_index(timestamptz) from public, anon, authenticated;
revoke all on function sp_midnight(date) from public, anon, authenticated;
revoke all on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, date, date, text, timestamptz)
  from public, anon, authenticated;
grant execute on function sp_month_index(timestamptz) to service_role;
grant execute on function sp_midnight(date) to service_role;
grant execute on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, date, date, text, timestamptz)
  to service_role;
