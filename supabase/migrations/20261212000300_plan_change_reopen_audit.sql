-- Anota.Ai — trilha de auditoria da reabertura manual da sincronização (C4b-1)
--
-- reopen_plan_change_sync passa a registrar a reabertura em subscription_plan_change_ops (só inclusão), na mesma
-- transação da reabertura: ou as duas acontecem, ou nenhuma. Registra o pedido, o tipo ('reopen'), o resultado
-- ('reopened'), o valor-alvo da nova sincronização e o momento (created_at). Não há identidade de operador
-- disponível no banco (a função é chamada pelo service_role), então nenhuma é registrada.
-- Registros anteriores não são alterados. A quarentena continua considerando só kind = 'revert'.

alter table subscription_plan_change_ops drop constraint subscription_plan_change_ops_kind_check;
alter table subscription_plan_change_ops add constraint subscription_plan_change_ops_kind_check
  check (kind in ('apply', 'revert', 'reopen'));
alter table subscription_plan_change_ops drop constraint subscription_plan_change_ops_outcome_check;
alter table subscription_plan_change_ops add constraint subscription_plan_change_ops_outcome_check
  check (outcome in ('done', 'uncertain', 'unavailable', 'refused', 'mismatch', 'reopened'));
-- 'reopen' só com 'reopened' e vice-versa
alter table subscription_plan_change_ops add constraint subscription_plan_change_ops_reopen_check
  check ((kind = 'reopen') = (outcome = 'reopened'));

create or replace function reopen_plan_change_sync(p_change_id uuid)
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
  -- Trilha de auditoria (mesma transação): alvo = valor do plano aplicado, que a nova sincronização vai gravar.
  insert into subscription_plan_change_ops (change_id, kind, target_cents, outcome, error)
  values (c.id, 'reopen', c.to_price_cents, 'reopened', null);
  return 'reopened';
end;
$$;
