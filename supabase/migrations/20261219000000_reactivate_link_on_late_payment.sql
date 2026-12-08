-- Anota.Ai — reativação do vínculo no histórico quando o pagamento tardio reativa a assinatura
-- (E5.1, correção do achado ALTO A-1 do scan de auditoria completa de 2026-12-08)
--
-- O defeito: o trial expira, o lifecycle (E1) marca a assinatura 'expired' E encerra a linha
-- 'active' de billing_subscriptions (regra A1/M1 da E1). O cliente paga a 1ª cobrança depois
-- (o vencimento dela é a própria data de fim do trial — caminho normal, não edge) e o
-- apply_payment_event confirmado reativa a assinatura para 'active', mas nada reativava a linha
-- do histórico. Resultado reproduzido pelo scan: request_plan_change → 'not_linked' e
-- begin_subscription_checkout → 'already_subscribed'. Cliente pagante, travado para sempre na
-- troca de plano. É o mesmo tipo de defeito que a E1 corrigiu (A1), reaparecendo na outra
-- transição.
--
-- Saída escolhida (b): o apply_payment_event reativa a linha do histórico junto com a
-- assinatura, no mesmo IF que executa o UPDATE em subscriptions. Por que não as outras:
--   (a) o lifecycle não encerrar a linha na expiração do trial reabre o A1 da E1 — begin
--       devolve 'previous_open' para expired/canceled com QUALQUER linha aberta, e o cliente
--       que NÃO pagou o trial ficaria travado na reassinatura;
--   (c) request_plan_change aceitar a linha 'ended' conserta só um consumidor e deixa o
--       modelo mentindo (assinatura vigente sem linha ativa), empurrando o problema para o
--       próximo consumidor do vínculo.
-- (b) restaura a invariante "linha aberta ⟺ assinatura não-terminal" e cobre também a
-- reativação de 'past_due' (cujas linhas não são encerradas — sem efeito prático) e qualquer
-- outro status não-terminal que chegue ao UPDATE. 'canceled' não reativa: o ramo confirmed
-- retorna reconcile_canceled_subscription antes do UPDATE (comportamento M-1 do scan,
-- preservado — a reassinatura por begin continua sendo o caminho).
--
-- A função é redefinida por inteiro (mesma assinatura, corpo da E5 + o bloco marcado E5.1);
-- o caminho vigente fora do bloco é idêntico ao de 20261218000000_late_events.sql.
--
-- Emenda M-3 (mesmo pacote, antes do merge; achado médio M-3 do scan, avaliado na auditoria
-- da E5.1): o ramo 'confirmed' do caminho corrente consulta businesses.deleted_at logo após
-- registrar o pagamento como 'paid' e antes de qualquer concessão. Conta excluída → retorno
-- 'reconcile_deleted_account' (conciliação humana, sem crédito e sem reativação). Estorno de
-- conta excluída continua aplicado (ramo 'refunded', fora da guarda) e o ramo histórico (C4f)
-- já não concedia — nenhum dos dois muda. Resíduo aceito e registrado: 'overdue' de conta
-- excluída só marcaria past_due + tolerância numa assinatura que ninguém mais usa (sem crédito,
-- sem reativação, sem envio pela E2.1 e sem troca de plano, que já filtra deleted_at) — inerte,
-- fora do escopo mínimo.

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
  v_deleted_at timestamptz;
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

    -- E5.1 (M-3 do scan de auditoria completa, 2026-12-08): pagamento de conta excluída não
    -- concede crédito nem reativa a assinatura. O fato (dinheiro recebido) já foi registrado
    -- acima como 'paid'; o que se bloqueia é o benefício. Um único IF cobre pacote, cota de
    -- ciclo e reativação (que vem depois, no mesmo IF de avanço de período). O retorno
    -- reconcile_* flui para a view de atenção via finish_billing_event (genérico para
    -- ^(reconcile|rejected)_), sem tocar o TS — e é o destino certo: dinheiro recebido de conta
    -- excluída é item de conciliação (possível devolução), não aplicação automática. A leitura
    -- de businesses.deleted_at acontece sob a mesma serialização dos eventos do negócio (o lock
    -- FOR UPDATE na linha de subscriptions, tomado no início da função); deleted_at nunca é
    -- limpo por nenhum escritor, então retry nunca mudaria o resultado — concluir, não pendurar.
    -- Estorno (ramo refunded) NÃO passa por aqui e continua aplicado. Limite honesto: a guarda
    -- estanca o dano local (crédito + reativação de conta purgada); não cancela a recorrência no
    -- provedor (isso é a C4b-3) — a exclusão não deve ser vendida como "cancelamento da cobrança".
    select deleted_at into v_deleted_at from businesses where id = p_business_id;
    if v_deleted_at is not null then return 'reconcile_deleted_account'; end if;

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
      -- E5.1 (A-1 do scan de auditoria completa, 2026-12-08): a reativação tardia da assinatura
      -- reativa também o vínculo no histórico. O lifecycle (E1) encerra a linha 'active' ao expirar
      -- o trial; sem isso, o pagamento tardio da 1ª cobrança volta a assinatura para 'active' mas
      -- request_plan_change devolve 'not_linked' (exige linha 'active' com o id vigente) e
      -- begin_subscription_checkout devolve 'already_subscribed' — cliente pagante travado para
      -- sempre na troca de plano. A reativação acontece junto com a reativação da assinatura (mesmo
      -- IF) e só para a linha da própria assinatura vigente (o ramo histórico nunca chega aqui:
      -- v_historical é falso quando o id do evento é o vigente). A guarda "sem outra linha aberta"
      -- cobre a corrida em que um novo checkout foi iniciado enquanto 'expired': sem ela, a
      -- reativação violaria billing_subscriptions_open_uq e o evento falharia; com ela, a linha
      -- antiga fica encerrada e o checkout em voo segue (caso raro, sem erro). Não há reativação
      -- quando a assinatura está 'canceled' (o ramo confirmed retorna reconcile_* antes daqui) —
      -- nesse caso a reassinatura por begin continua sendo o caminho, como a E1 provou.
      update billing_subscriptions bs
         set status = 'active', ended_at = null, updated_at = now()
       where bs.business_id = p_business_id
         and bs.provider = p_provider
         and bs.provider_subscription_id = p_provider_subscription_id
         and bs.status = 'ended'
         and not exists (select 1 from billing_subscriptions o
                          where o.business_id = p_business_id and o.status <> 'ended');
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
