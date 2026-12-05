-- Anota.Ai — troca de plano agendada (C4b-1)
--
-- Upgrade e downgrade entram em vigor no próximo ciclo, sem cobrança proporcional, usando o pending_plan e o
-- apply_payment_event da C3 (que já aceita o plano atual ou o pending_plan e só torna o novo plano atual quando
-- o pagamento correspondente é confirmado). Nenhuma função da C3 é alterada.
--
-- 1. subscription_plan_changes: histórico de pedidos (nunca apagado). No máximo um pedido em aberto por negócio.
--      requested  pending_plan gravado; valor no provedor ainda não confirmado
--      synced     valor do novo plano confirmado no provedor (assinatura e cobranças pendentes)
--      applied    pagamento do novo plano aplicado (plan = to_plan) — marcado por trigger em subscriptions
--      reverting  reversão pedida (pending_plan limpo); valor anterior ainda não confirmado no provedor
--      reverted   valor anterior confirmado no provedor
--    sync_state: pending | done | failed (recusa definitiva do provedor; nova tentativa manual)
-- 2. subscription_plan_change_ops: registro de cada tentativa de sincronização e do resultado (só inclusão).
-- 3. Reserva de sincronização (token + prazo) no pedido: uma sincronização por vez; resultado só com o token
--    vigente (fencing), no mesmo padrão da C4a.
-- 4. subscriptions.cancel_requested_at: pedido de cancelamento (gravado pela C4b-2). Aqui só bloqueia a troca.

alter table subscriptions add column cancel_requested_at timestamptz;

create table subscription_plan_changes (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  billing_subscription_id uuid not null references billing_subscriptions (id),
  provider text not null,
  provider_subscription_id text not null,
  from_plan plan_t not null check (from_plan in ('essencial', 'profissional')),
  to_plan plan_t not null check (to_plan in ('essencial', 'profissional')),
  direction text not null check (direction in ('upgrade', 'downgrade')),
  from_price_cents int not null check (from_price_cents > 0),
  to_price_cents int not null check (to_price_cents > 0),
  requested_by uuid,
  confirmed_at timestamptz,                     -- confirmação explícita (obrigatória no upgrade)
  status text not null default 'requested'
    check (status in ('requested', 'synced', 'applied', 'reverting', 'reverted')),
  sync_state text not null default 'pending' check (sync_state in ('pending', 'done', 'failed')),
  sync_token uuid,
  sync_locked_until timestamptz,
  sync_attempts int not null default 0,
  last_sync_error text,
  created_at timestamptz not null default now(),
  synced_at timestamptz,
  applied_at timestamptz,
  revert_requested_at timestamptz,
  reverted_at timestamptz,
  updated_at timestamptz not null default now(),
  check (from_plan <> to_plan),
  check (direction <> 'upgrade' or confirmed_at is not null)
);
-- No máximo um pedido em aberto por negócio.
create unique index subscription_plan_changes_open_uq on subscription_plan_changes (business_id)
  where status in ('requested', 'synced', 'reverting');
create index subscription_plan_changes_business_idx on subscription_plan_changes (business_id, created_at);

create table subscription_plan_change_ops (
  id bigint generated always as identity primary key,
  change_id uuid not null references subscription_plan_changes (id) on delete cascade,
  kind text not null check (kind in ('apply', 'revert')),
  target_cents int not null,
  outcome text not null check (outcome in ('done', 'uncertain', 'unavailable', 'refused', 'mismatch')),
  error text check (char_length(error) <= 500),
  created_at timestamptz not null default now()
);
create index subscription_plan_change_ops_change_idx on subscription_plan_change_ops (change_id, id);

-- Pedido: plano, preços, negócio e assinatura nunca mudam depois de gravados.
create function subscription_plan_changes_guard() returns trigger
  language plpgsql set search_path = public as $$
begin
  if new.business_id is distinct from old.business_id or new.billing_subscription_id is distinct from old.billing_subscription_id
     or new.provider_subscription_id is distinct from old.provider_subscription_id
     or new.from_plan is distinct from old.from_plan or new.to_plan is distinct from old.to_plan
     or new.from_price_cents is distinct from old.from_price_cents or new.to_price_cents is distinct from old.to_price_cents
     or new.confirmed_at is distinct from old.confirmed_at then
    raise exception 'subscription_plan_changes: dados do pedido não podem ser alterados' using errcode = '23514';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger subscription_plan_changes_guard before update on subscription_plan_changes
  for each row execute function subscription_plan_changes_guard();

-- Pedido aplicado: o novo plano passou a ser o atual (apply_payment_event, pagamento confirmado).
create function subscription_plan_change_applied() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  if new.plan is distinct from old.plan then
    update subscription_plan_changes
       set status = 'applied', applied_at = now()
     where business_id = new.business_id and status in ('requested', 'synced') and to_plan = new.plan;
  end if;
  return new;
end;
$$;
create trigger subscriptions_plan_change_applied after update of plan on subscriptions
  for each row execute function subscription_plan_change_applied();

alter table subscription_plan_changes enable row level security;
alter table subscription_plan_change_ops enable row level security;
-- sem policies: acesso só pelo service role
revoke all on subscription_plan_changes from public, anon, authenticated;
revoke all on subscription_plan_change_ops from public, anon, authenticated;
grant select on subscription_plan_changes to service_role;
grant select on subscription_plan_change_ops to service_role;
revoke all on function subscription_plan_changes_guard() from public, anon, authenticated;
revoke all on function subscription_plan_change_applied() from public, anon, authenticated;

-- ============================================================
-- Pedido de troca
-- ============================================================
-- Resultado (status):
--   ok                     pedido criado; pending_plan gravado (change_id)
--   duplicate              já existe pedido em aberto para o MESMO plano (change_id existente; nada novo)
--   change_pending         já existe pedido em aberto para outro plano (reverter antes)
--   confirmation_required  upgrade sem confirmação explícita
--   same_plan              plano pedido já é o atual
--   not_active             assinatura não está active
--   cancel_requested       há pedido de cancelamento
--   not_linked             sem assinatura vigente vinculada no provedor
--   unsupported_plan       plano atual fora de venda (plano antigo)
--   pending_plan_conflict  pending_plan gravado por outro fluxo
--   unknown_business
create function request_plan_change(p_business_id uuid, p_plan plan_t, p_confirm_upgrade boolean default false, p_requested_by uuid default null)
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

  select * into open_change from subscription_plan_changes c
   where c.business_id = p_business_id and c.status in ('requested', 'synced', 'reverting') for update;
  if open_change.id is not null then
    if open_change.status <> 'reverting' and open_change.to_plan = p_plan then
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

-- ============================================================
-- Reversão (só enquanto nenhuma cobrança com o novo valor foi paga)
-- ============================================================
-- Resultado: ok | not_open | in_progress (sincronização em curso) | new_value_paid | already_applied
create function revert_plan_change(p_business_id uuid, p_change_id uuid)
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
  -- Pagamento já registrado com o novo plano depois do pedido: não reverte (o valor novo já foi cobrado).
  if exists (select 1 from payments p
              where p.business_id = p_business_id and p.kind = 'subscription' and p.plan = c.to_plan
                and p.status = 'paid' and p.paid_at >= c.created_at) then
    return 'new_value_paid';
  end if;

  update subscription_plan_changes
     set status = 'reverting', sync_state = 'pending', revert_requested_at = now(),
         sync_token = null, sync_locked_until = null, last_sync_error = null
   where id = c.id;
  update subscriptions set pending_plan = null, updated_at = now()
   where business_id = p_business_id and pending_plan = c.to_plan;
  return 'ok';
end;
$$;

-- ============================================================
-- Sincronização com o provedor (reserva + fencing)
-- ============================================================
-- Reserva a sincronização do pedido. Resultado (status):
--   claimed      token e valor-alvo (novo preço em requested/synced; preço anterior em reverting)
--   in_progress  outra sincronização com reserva vigente
--   nothing      nada a sincronizar (já confirmado, aplicado, revertido, recusado (failed) ou inexistente)
create function claim_plan_change_sync(p_change_id uuid, p_lease_seconds int default 120)
  returns table (status text, sync_token uuid, provider_subscription_id text, target_cents int, kind text)
  language plpgsql security definer set search_path = public as $$
declare
  c subscription_plan_changes;
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;
  select * into c from subscription_plan_changes where id = p_change_id for update;
  if not found or c.status not in ('requested', 'synced', 'reverting') or c.sync_state in ('done', 'failed') then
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

-- Registra o resultado (sempre, em subscription_plan_change_ops) e libera a reserva. Só o token vigente.
--   done                valor confirmado no provedor (lido de volta): requested → synced; reverting → reverted
--   uncertain/unavailable/mismatch   sem confirmação: continua pendente (nova tentativa é segura: PUT idempotente)
--   refused             recusa definitiva do provedor: sync_state failed (nova tentativa manual)
-- Resultado: recorded | lost (reserva de outro) | stale (pedido mudou de estado durante a sincronização)
create function finish_plan_change_sync(p_change_id uuid, p_token uuid, p_target_cents int, p_outcome text, p_error text default null)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  c subscription_plan_changes;
  expected int;
  op_kind text;
begin
  if p_token is null or p_outcome is null or p_outcome not in ('done', 'uncertain', 'unavailable', 'refused', 'mismatch') then
    raise exception 'parâmetros inválidos' using errcode = '22023';
  end if;
  select * into c from subscription_plan_changes where id = p_change_id for update;
  if not found or c.sync_token is distinct from p_token then return 'lost'; end if;

  op_kind := case when c.status = 'reverting' then 'revert' else 'apply' end;
  expected := case when c.status = 'reverting' then c.from_price_cents else c.to_price_cents end;
  insert into subscription_plan_change_ops (change_id, kind, target_cents, outcome, error)
  values (c.id, op_kind, p_target_cents, p_outcome, left(p_error, 500));

  -- O alvo mudou (ex.: reversão pedida durante a sincronização): o resultado não vale para o estado atual.
  if p_target_cents is distinct from expected or c.status not in ('requested', 'synced', 'reverting') then
    update subscription_plan_changes set sync_token = null, sync_locked_until = null where id = c.id;
    return 'stale';
  end if;

  update subscription_plan_changes
     set sync_token = null,
         sync_locked_until = null,
         sync_state = case p_outcome when 'done' then 'done' when 'refused' then 'failed' else 'pending' end,
         last_sync_error = case when p_outcome = 'done' then null else left(coalesce(p_error, p_outcome), 500) end,
         status = case when p_outcome <> 'done' then status
                       when status = 'reverting' then 'reverted' else 'synced' end,
         synced_at = case when p_outcome = 'done' and status <> 'reverting' then now() else synced_at end,
         reverted_at = case when p_outcome = 'done' and status = 'reverting' then now() else reverted_at end
   where id = c.id;
  return 'recorded';
end;
$$;

-- Nova tentativa manual depois de recusa definitiva (sync_state failed → pending).
create function retry_plan_change_sync(p_change_id uuid)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update subscription_plan_changes set sync_state = 'pending'
   where id = p_change_id and sync_state = 'failed' and status in ('requested', 'synced', 'reverting');
  return found;
end;
$$;

revoke all on function request_plan_change(uuid, plan_t, boolean, uuid) from public, anon, authenticated;
revoke all on function revert_plan_change(uuid, uuid) from public, anon, authenticated;
revoke all on function claim_plan_change_sync(uuid, int) from public, anon, authenticated;
revoke all on function finish_plan_change_sync(uuid, uuid, int, text, text) from public, anon, authenticated;
revoke all on function retry_plan_change_sync(uuid) from public, anon, authenticated;
grant execute on function request_plan_change(uuid, plan_t, boolean, uuid) to service_role;
grant execute on function revert_plan_change(uuid, uuid) to service_role;
grant execute on function claim_plan_change_sync(uuid, int) to service_role;
grant execute on function finish_plan_change_sync(uuid, uuid, int, text, text) to service_role;
grant execute on function retry_plan_change_sync(uuid) to service_role;
