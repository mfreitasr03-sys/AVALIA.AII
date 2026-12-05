-- Anota.Ai — correção da corrida entre reversão de troca de plano, pagamento do novo valor e sincronização (C4b-1)
--
-- Problema corrigido: revert_plan_change limpava subscriptions.pending_plan ANTES de o provedor confirmar o valor
-- anterior. Um pagamento com o novo valor processado nessa janela (ou depois de uma reversão recusada/incerta)
-- caía em reconcile_unexpected_plan: pago e sem franquia.
--
-- A. revert_plan_change não limpa mais o pending_plan: o novo plano continua aceito enquanto a reversão não for
--    confirmada no provedor.
-- B. finish_plan_change_sync limpa o pending_plan só quando a reversão é confirmada ('done' + reverting + alvo =
--    preço anterior + token vigente), travando subscriptions ANTES do pedido (mesma ordem de request/revert/C3).
-- C. Trigger: pagamento do novo plano durante 'reverting' prevalece — o pedido vira 'applied', o token da
--    reversão é invalidado e uma nova sincronização com o valor do plano aplicado fica pendente.
-- D. Efeito externo: o PUT da reversão pode já ter sido enviado (o token não desfaz a chamada). Por isso o prazo
--    da reserva antiga NÃO é zerado pelo trigger: a nova sincronização só é reservada depois que ele vence (a
--    chamada antiga já terminou ou foi abortada pelo timeout do cliente) e então reescreve e confere por leitura o
--    valor do plano aplicado. claim_plan_change_sync passa a aceitar 'applied' com sincronização pendente, e
--    request_plan_change trata esse pedido como em aberto (change_pending) até a sincronização ser confirmada.

-- ------------------------------------------------------------ pedido: applied com sincronização pendente bloqueia novo pedido
create or replace function request_plan_change(p_business_id uuid, p_plan plan_t, p_confirm_upgrade boolean default false, p_requested_by uuid default null)
  returns table (status text, change_id uuid)
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  bs billing_subscriptions;
  open_change subscription_plan_changes;
  from_price int;
  to_price int;
  dir text;
  new_id uuid;
begin
  if p_plan is null or p_plan not in ('essencial', 'profissional') then
    raise exception 'plano fora de venda' using errcode = '22023';
  end if;

  -- Mesmo lock de apply_payment_event, reserve_credit e do checkout: serializa por negócio.
  select sub.* into s
    from subscriptions sub join businesses b on b.id = sub.business_id
   where sub.business_id = p_business_id and b.deleted_at is null
     for update of sub;
  if not found then return query select 'unknown_business'::text, null::uuid; return; end if;

  -- Em aberto: requested/synced/reverting, ou applied com sincronização ainda não confirmada (correção da
  -- reversão superada): um novo pedido esperaria por ela para não cruzar dois alvos no provedor.
  select * into open_change from subscription_plan_changes c
   where c.business_id = p_business_id
     and (c.status in ('requested', 'synced', 'reverting') or (c.status = 'applied' and c.sync_state <> 'done'))
   order by c.created_at desc limit 1 for update;
  if open_change.id is not null then
    if open_change.status in ('requested', 'synced') and open_change.to_plan = p_plan then
      return query select 'duplicate'::text, open_change.id; return;
    end if;
    return query select 'change_pending'::text, open_change.id; return;
  end if;

  if s.status <> 'active' then return query select 'not_active'::text, null::uuid; return; end if;
  if s.cancel_requested_at is not null then return query select 'cancel_requested'::text, null::uuid; return; end if;
  if s.plan is null or s.plan not in ('essencial', 'profissional') then
    return query select 'unsupported_plan'::text, null::uuid; return;
  end if;
  if s.plan = p_plan then return query select 'same_plan'::text, null::uuid; return; end if;
  if s.pending_plan is not null then return query select 'pending_plan_conflict'::text, null::uuid; return; end if;

  select * into bs from billing_subscriptions b
   where b.business_id = p_business_id and b.status = 'active'
     and b.provider_subscription_id = s.provider_subscription_id;
  if bs.id is null or s.provider_subscription_id is null then
    return query select 'not_linked'::text, null::uuid; return;
  end if;

  select o.price_cents into from_price from plan_offer(s.plan) o;
  select o.price_cents into to_price from plan_offer(p_plan) o;
  dir := case when to_price > from_price then 'upgrade' else 'downgrade' end;
  if dir = 'upgrade' and not coalesce(p_confirm_upgrade, false) then
    return query select 'confirmation_required'::text, null::uuid; return;
  end if;

  insert into subscription_plan_changes (business_id, billing_subscription_id, provider, provider_subscription_id,
                                         from_plan, to_plan, direction, from_price_cents, to_price_cents,
                                         requested_by, confirmed_at)
  values (p_business_id, bs.id, bs.provider, bs.provider_subscription_id, s.plan, p_plan, dir, from_price, to_price,
          p_requested_by, case when p_confirm_upgrade then now() end)
  returning id into new_id;

  update subscriptions set pending_plan = p_plan, updated_at = now() where business_id = p_business_id;
  return query select 'ok'::text, new_id;
end;
$$;

-- ------------------------------------------------------------ A
create or replace function revert_plan_change(p_business_id uuid, p_change_id uuid)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  c subscription_plan_changes;
begin
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'not_open'; end if;
  select * into c from subscription_plan_changes where id = p_change_id and business_id = p_business_id for update;
  if not found then return 'not_open'; end if;
  if c.status = 'applied' then return 'already_applied'; end if;
  if c.status not in ('requested', 'synced') then return 'not_open'; end if;
  if c.sync_locked_until > now() then return 'in_progress'; end if;
  if exists (select 1 from payments p
              where p.business_id = p_business_id and p.kind = 'subscription' and p.plan = c.to_plan
                and p.status = 'paid' and p.paid_at >= c.created_at) then
    return 'new_value_paid';
  end if;

  -- pending_plan preservado: só é limpo quando o provedor confirmar o valor anterior (finish_plan_change_sync).
  update subscription_plan_changes
     set status = 'reverting', sync_state = 'pending', revert_requested_at = now(),
         sync_token = null, sync_locked_until = null, last_sync_error = null
   where id = c.id;
  return 'ok';
end;
$$;

-- ------------------------------------------------------------ C
create or replace function subscription_plan_change_applied() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  if new.plan is distinct from old.plan then
    -- Pedido normal: aplicado (sincronização já confirmada ou ainda pendente com o mesmo alvo).
    update subscription_plan_changes
       set status = 'applied', applied_at = now()
     where business_id = new.business_id and status in ('requested', 'synced') and to_plan = new.plan;
    -- Reversão superada pelo pagamento do novo plano: aplica, invalida o token da reversão e agenda nova
    -- sincronização para o valor do plano aplicado. O prazo da reserva antiga é MANTIDO (efeito externo, D).
    update subscription_plan_changes
       set status = 'applied', applied_at = now(), sync_state = 'pending', sync_token = null,
           last_sync_error = 'reversão superada pelo pagamento do novo plano; valor do plano aplicado a sincronizar'
     where business_id = new.business_id and status = 'reverting' and to_plan = new.plan;
  end if;
  return new;
end;
$$;

-- ------------------------------------------------------------ D (reserva aceita 'applied' pendente)
create or replace function claim_plan_change_sync(p_change_id uuid, p_lease_seconds int default 120)
  returns table (status text, sync_token uuid, provider_subscription_id text, target_cents int, kind text)
  language plpgsql security definer set search_path = public as $$
declare
  c subscription_plan_changes;
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;
  select * into c from subscription_plan_changes where id = p_change_id for update;
  if not found or c.status not in ('requested', 'synced', 'reverting', 'applied') or c.sync_state in ('done', 'failed') then
    return query select 'nothing'::text, null::uuid, null::text, null::int, null::text; return;
  end if;
  if c.sync_locked_until > now() then
    return query select 'in_progress'::text, null::uuid, null::text, null::int, null::text; return;
  end if;
  update subscription_plan_changes
     set sync_token = gen_random_uuid(), sync_locked_until = now() + make_interval(secs => p_lease_seconds),
         sync_attempts = sync_attempts + 1
   where id = c.id
  returning * into c;
  return query select 'claimed'::text, c.sync_token, c.provider_subscription_id,
                      case when c.status = 'reverting' then c.from_price_cents else c.to_price_cents end,
                      case when c.status = 'reverting' then 'revert' else 'apply' end;
end;
$$;

-- ------------------------------------------------------------ B
create or replace function finish_plan_change_sync(p_change_id uuid, p_token uuid, p_target_cents int, p_outcome text, p_error text default null)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  biz uuid;
  c subscription_plan_changes;
  expected int;
  op_kind text;
begin
  if p_token is null or p_outcome is null or p_outcome not in ('done', 'uncertain', 'unavailable', 'refused', 'mismatch') then
    raise exception 'parâmetros inválidos' using errcode = '22023';
  end if;
  -- Ordem de travas: subscriptions → pedido (a mesma de request/revert e do apply_payment_event + trigger).
  select business_id into biz from subscription_plan_changes where id = p_change_id;
  if biz is null then return 'lost'; end if;
  perform 1 from subscriptions where business_id = biz for update;
  select * into c from subscription_plan_changes where id = p_change_id for update;
  if c.sync_token is distinct from p_token then return 'lost'; end if; -- inclui token invalidado pelo trigger

  op_kind := case when c.status = 'reverting' then 'revert' else 'apply' end;
  expected := case when c.status = 'reverting' then c.from_price_cents else c.to_price_cents end;
  insert into subscription_plan_change_ops (change_id, kind, target_cents, outcome, error)
  values (c.id, op_kind, p_target_cents, p_outcome, left(p_error, 500));

  if p_target_cents is distinct from expected or c.status not in ('requested', 'synced', 'reverting', 'applied') then
    update subscription_plan_changes set sync_token = null, sync_locked_until = null where id = c.id;
    return 'stale';
  end if;

  update subscription_plan_changes
     set sync_token = null,
         sync_locked_until = null,
         sync_state = case p_outcome when 'done' then 'done' when 'refused' then 'failed' else 'pending' end,
         last_sync_error = case when p_outcome = 'done' then null else left(coalesce(p_error, p_outcome), 500) end,
         status = case when p_outcome <> 'done' then status
                       when status = 'reverting' then 'reverted'
                       when status = 'requested' then 'synced'
                       else status end, -- synced / applied permanecem
         synced_at = case when p_outcome = 'done' and status <> 'reverting' then now() else synced_at end,
         reverted_at = case when p_outcome = 'done' and status = 'reverting' then now() else reverted_at end
   where id = c.id;

  -- Reversão confirmada no provedor: só agora o novo plano deixa de ser aceito.
  if p_outcome = 'done' and c.status = 'reverting' then
    update subscriptions set pending_plan = null, updated_at = now()
     where business_id = c.business_id and pending_plan = c.to_plan;
  end if;
  return 'recorded';
end;
$$;

-- retry manual também vale para 'applied' (nova sincronização recusada)
create or replace function retry_plan_change_sync(p_change_id uuid)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update subscription_plan_changes set sync_state = 'pending'
   where id = p_change_id and sync_state = 'failed' and status in ('requested', 'synced', 'reverting', 'applied');
  return found;
end;
$$;
