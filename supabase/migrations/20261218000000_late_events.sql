-- Anota.Ai — eventos tardios de assinaturas anteriores (C4f, etapa E5)
--
-- Substitui apply_payment_event (mesma assinatura; o caminho da assinatura vigente é idêntico ao de
-- 20261208000200_payment_cycles.sql — só entram o desvio para o ramo histórico e a sua execução).
--
-- Problema: o processador (C3c) só roteava pela assinatura vigente (subscriptions.provider_subscription_id).
-- Evento de uma assinatura substituída/encerrada (estorno, vencimento ou pagamento que chega depois da
-- troca) não encontrava o negócio, ficava "unlinked" e esgotava as tentativas sem nunca ser aplicado.
-- O histórico em billing_subscriptions existe justamente para identificar esses eventos (C4a: único por
-- (provider, provider_subscription_id) — no máximo uma linha por assinatura, sem ambiguidade).
--
-- Desenho (decisão de banco):
-- 1. Roteamento: o processador consulta o histórico quando a vigente não casa (ver process-events.ts);
--    aqui, a mesma conferência é refeita: o evento é "histórico" quando a assinatura informada difere da
--    vigente E consta de billing_subscriptions DESTE negócio. Assinatura diferente da vigente e fora do
--    histórico do negócio continua rejected_subscription, como hoje.
-- 2. Matriz de efeitos do ramo histórico (a vigente nunca é tocada: sem transição de status, sem
--    grace_until, sem cota nova e sem mudar provider_subscription_id):
--      pagamento EXISTENTE:
--        refunded  → aplicado como no caminho vigente (status + revogação do saldo restante da
--                    concessão daquele pagamento — o dinheiro é do pagamento, não da assinatura atual);
--        overdue   → só registra o fato no pagamento (status overdue); duplicate/ignored_stale iguais;
--        canceled  → só o pagamento, com as mesmas respostas do caminho vigente;
--        confirmed → o fato é registrado no pagamento (paid + paid_at), mas NÃO concede cota nem
--                    avança a vigente: reconcile_historical_payment (decisão humana: estorno ou
--                    ajuste manual de crédito).
--      pagamento DESCONHECIDO:
--        qualquer evento → reconcile_historical_payment, sem registrar pagamento e sem conceder nada:
--        a assinatura que pagaria já foi substituída/encerrada; o evento concluído fica visível na
--        view billing_events_attention para conciliação humana.
-- 3. Sem ciclo: o ramo histórico não valida ciclo nem continuidade (o ciclo do pagamento existente foi
--    validado quando ele foi registrado; e ciclos da assinatura antiga podem se sobrepor aos da nova
--    sem que isso seja incoerência). As datas informadas são ignoradas neste ramo.

create or replace function apply_payment_event(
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
  v_historical boolean := false;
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
    if coalesce(btrim(p_provider_subscription_id), '') = '' then
      return 'rejected_subscription';
    end if;

    -- C4f: assinatura do evento não é a vigente, mas consta do histórico deste negócio.
    v_historical := s.provider_subscription_id is not null
                    and s.provider_subscription_id <> p_provider_subscription_id
                    and exists (select 1 from billing_subscriptions bs
                                 where bs.provider = p_provider
                                   and bs.provider_subscription_id = p_provider_subscription_id
                                   and bs.business_id = p_business_id);
    if not v_historical then
      if s.provider_subscription_id is not null and s.provider_subscription_id <> p_provider_subscription_id then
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
    end if;
  else
    if p_credits is distinct from offer.pack_credits or p_amount_cents <> offer.pack_price_cents then
      return 'rejected_amount';
    end if;
    if p_due_date is not null or p_next_due_date is not null or p_provider_subscription_id is not null then
      return 'rejected_period';
    end if;
  end if;

  -- ---------------------------------------------------------------- C4f: evento tardio
  -- A assinatura do evento é histórica: os efeitos são só sobre o pagamento dela. A vigente
  -- (outra assinatura) não é lida nem escrita além da trava inicial, e nenhuma cota é criada.
  if v_historical then
    select * into pay from payments
     where provider = p_provider and provider_payment_id = p_provider_payment_id for update;
    if not found then
      -- Pagamento desconhecido de assinatura encerrada: nada é registrado nem concedido;
      -- o evento concluído com reconcile_* fica na view de atenção para conciliação humana.
      return 'reconcile_historical_payment';
    end if;
    -- O mesmo pagamento nunca muda de negócio, tipo, plano, valor ou créditos
    if pay.business_id <> p_business_id or pay.kind <> p_kind or pay.plan <> p_plan or pay.amount_cents <> p_amount_cents
       or pay.credits is distinct from p_credits then
      return 'rejected_mismatch';
    end if;

    if p_event = 'confirmed' then
      if pay.status = 'paid' then return 'duplicate'; end if;
      if pay.status in ('refunded', 'canceled') then return 'ignored_stale'; end if;
      -- O fato (dinheiro recebido) é registrado no pagamento existente, sem concessão e sem
      -- tocar a vigente: quem decide o destino (estorno ou ajuste manual) é a conciliação.
      update payments set status = 'paid', paid_at = happened_at, updated_at = now() where id = pay.id;
      return 'reconcile_historical_payment';
    end if;

    if p_event = 'overdue' then
      if pay.status = 'overdue' then return 'duplicate'; end if;
      if pay.status in ('paid', 'refunded', 'canceled') then return 'ignored_stale'; end if;
      update payments set status = 'overdue', updated_at = now() where id = pay.id;
      return 'applied'; -- só o pagamento: a vigente não vira past_due nem ganha grace_until
    end if;

    if p_event = 'refunded' then
      if pay.status = 'refunded' then return 'duplicate'; end if;
      was_paid := pay.status = 'paid';
      update payments set status = 'refunded', updated_at = now() where id = pay.id;
      if not was_paid then return 'reconcile_refund_without_confirmation'; end if;
      -- Revoga o saldo restante da concessão do pagamento; o já consumido não volta.
      select * into g from credit_grants where payment_id = pay.id;
      if found and not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type in ('expire', 'revoke')) then
        insert into credit_ledger (business_id, grant_id, entry_type, amount)
        values (p_business_id, g.id, 'revoke', -g.remaining);
      end if;
      return 'applied';
    end if;

    -- canceled
    if pay.status = 'canceled' then return 'duplicate'; end if;
    if pay.status = 'refunded' then return 'ignored_stale'; end if;
    if pay.status = 'paid' then return 'reconcile_paid_payment_canceled'; end if;
    update payments set status = 'canceled', updated_at = now() where id = pay.id;
    return 'applied';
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

revoke all on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, date, date, text, timestamptz)
  from public, anon, authenticated;
grant execute on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, date, date, text, timestamptz)
  to service_role;
