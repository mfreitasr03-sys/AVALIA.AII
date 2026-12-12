-- Avalia.AI — E12v.1 (2/2): fila/view de billing só com provider = 'asaas'
--
-- Correção A-4 da auditoria E12 (spec E12v §5.2 item 2): a view
-- billing_events_attention (20261209000000) e requeue_billing_event
-- (20261210000000) excluíam só provider <> 'zapi'. Com um provedor WhatsApp
-- novo ('evolution', migration anterior), eventos de WhatsApp pendentes/
-- esgotados entrariam na fila de cobrança do Asaas e na view de atenção.
-- A seleção passa a ser positiva: só provider = 'asaas' é billing; qualquer
-- outro provedor (zapi, evolution, meta_cloud, futuro) fica fora por
-- construção, sem precisar enumerar exclusões.
--
-- Sem mudança de comportamento para eventos Asaas: mesmas colunas, mesmos
-- estados derivados e mesma semântica de requeue (só esgotado, não concluído,
-- sem reserva vigente). claim_billing_events/claim_billing_event não mudam:
-- já filtram por p_provider (default 'asaas') e são chamados só pelo
-- processador de billing.
--
-- Migrations já aplicadas não são editadas; esta substitui view e função.

create or replace view billing_events_attention with (security_invoker = true) as
select e.id,
       e.provider,
       e.external_id,
       e.event_type,
       e.payload ->> 'payment_id' as payment_id,
       case
         when e.processed_at is not null then 'reconciliation'
         when e.attempts >= billing_event_max_attempts() then 'exhausted'
         else 'retrying'
       end as attention,
       e.result,
       e.reconcile_reason,
       e.error,
       e.attempts,
       e.created_at,
       e.processed_at
  from webhook_events e
 where e.provider = 'asaas'
   and (
     (e.processed_at is not null and e.resolved_at is null and e.result ~ '^(reconcile|rejected)_')
     or (e.processed_at is null and e.error is not null)
     or (e.processed_at is null and e.attempts >= billing_event_max_attempts())
   );

create or replace function requeue_billing_event(p_id bigint)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update webhook_events
     set attempts = 0,
         error = null,
         locked_until = null,
         lock_token = null
   where id = p_id
     and provider = 'asaas'
     and processed_at is null
     and attempts >= billing_event_max_attempts()
     and (locked_until is null or locked_until < now());
  return found;
end;
$$;

-- create or replace preserva privilégios; reafirmados no padrão vigente.
revoke all on billing_events_attention from public, anon, authenticated;
grant select on billing_events_attention to service_role;
revoke all on function requeue_billing_event(bigint) from public, anon, authenticated;
grant execute on function requeue_billing_event(bigint) to service_role;
