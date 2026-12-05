-- Anota.Ai — quarentena após reversão incerta e reabertura manual da sincronização (C4b-1, revisão final)
--
-- 1. Quarentena: um PUT de reversão sem confirmação (outcome 'uncertain', ou 'unavailable' — a falha pode ter
--    ocorrido depois do envio) pode ser processado tardiamente pelo provedor. Se o pedido depois for 'applied'
--    (pagamento do novo plano venceu a reversão), a nova sincronização com o valor do plano aplicado só é
--    reservada 1 hora após a última dessas operações. Durante a espera, claim_plan_change_sync devolve
--    'quarantine' (sem reservar e sem efeito financeiro).
-- 2. reopen_plan_change_sync: operação manual (service_role) para reabrir a sincronização de um pedido
--    'applied'/'done' quando uma divergência de valor no provedor for confirmada. Não altera plano, pagamentos,
--    franquias nem o histórico de operações; recusa com reserva vigente; invalida o token anterior.

alter table subscription_plan_changes add column sync_reopened_at timestamptz;

-- Fim da quarentena de um pedido (null = sem quarentena).
create function plan_change_quarantine_until(p_change_id uuid) returns timestamptz
  language sql stable set search_path = public as $$
  select max(o.created_at) + interval '1 hour'
    from subscription_plan_change_ops o
   where o.change_id = p_change_id and o.kind = 'revert' and o.outcome in ('uncertain', 'unavailable')
$$;

create or replace function claim_plan_change_sync(p_change_id uuid, p_lease_seconds int default 120)
  returns table (status text, sync_token uuid, provider_subscription_id text, target_cents int, kind text)
  language plpgsql security definer set search_path = public as $$
declare
  c subscription_plan_changes;
  q timestamptz;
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
  -- Quarentena: pedido aplicado depois de reversão incerta espera 1 hora desde a última dessas operações.
  if c.status = 'applied' then
    q := plan_change_quarantine_until(c.id);
    if q is not null and q > now() then
      return query select 'quarantine'::text, null::uuid, null::text, null::int, null::text; return;
    end if;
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

-- Reabertura manual. Resultado: reopened | locked (reserva vigente) | not_applicable (não é applied/done) | not_found
create function reopen_plan_change_sync(p_change_id uuid)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  biz uuid;
  c subscription_plan_changes;
begin
  select business_id into biz from subscription_plan_changes where id = p_change_id;
  if biz is null then return 'not_found'; end if;
  -- Ordem de travas: subscriptions → pedido (a mesma de request/revert/finish e do apply_payment_event + trigger).
  perform 1 from subscriptions where business_id = biz for update;
  select * into c from subscription_plan_changes where id = p_change_id for update;
  if c.status <> 'applied' or c.sync_state <> 'done' then return 'not_applicable'; end if;
  if c.sync_locked_until > now() then return 'locked'; end if;
  update subscription_plan_changes
     set sync_state = 'pending',
         sync_token = null,          -- execução anterior não finaliza a operação reaberta
         sync_locked_until = null,
         sync_reopened_at = now(),
         last_sync_error = 'sincronização reaberta manualmente (divergência de valor no provedor)'
   where id = c.id;
  return 'reopened';
end;
$$;

revoke all on function plan_change_quarantine_until(uuid) from public, anon, authenticated;
revoke all on function reopen_plan_change_sync(uuid) from public, anon, authenticated;
grant execute on function plan_change_quarantine_until(uuid) to service_role;
grant execute on function reopen_plan_change_sync(uuid) to service_role;
