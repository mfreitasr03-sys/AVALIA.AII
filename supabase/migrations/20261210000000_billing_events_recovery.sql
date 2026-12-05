-- Anota.Ai — recuperação da fila de eventos financeiros (C3d)
--
-- 1. claim_billing_event: reserva UM evento específico (o que o webhook acabou de gravar). Assim o webhook
--    processa só o próprio evento e não consome tentativas de eventos antigos que estão falhando: a
--    retomada desses fica com o job /api/jobs/billing-events (claim_billing_events, em ordem de chegada).
--    Se houver evento anterior ainda pendente do MESMO pagamento, não reserva nada: o job aplica os dois
--    na ordem recebida. Mesmas regras de claim_billing_events (tentativas, prazo, lock_token novo).
--
-- 2. requeue_billing_event: operação MANUAL (SQL Editor, service_role) para devolver à fila um evento
--    esgotado depois que a causa foi corrigida (ex.: vínculo da assinatura gravado). Zera as tentativas;
--    não conclui, não altera resultado e não mexe em pagamentos ou créditos — quem aplica é o processador,
--    com a idempotência de apply_payment_event. Não reabre evento concluído nem reservado.

create function claim_billing_event(p_provider text, p_external_id text, p_lease_seconds int default 120)
  returns setof webhook_events
  language plpgsql security definer set search_path = public as $$
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;

  return query
  with picked as (
    select e.id
      from webhook_events e
     where e.provider = p_provider
       and e.external_id = p_external_id
       and e.processed_at is null
       and e.attempts < billing_event_max_attempts()
       and (e.locked_until is null or e.locked_until < now())
       and not exists (
         select 1
           from webhook_events o
          where o.provider = e.provider
            and o.processed_at is null
            and o.payload ->> 'payment_id' = e.payload ->> 'payment_id'
            and (o.created_at, o.id) < (e.created_at, e.id)
       )
     for update skip locked
  )
  update webhook_events e
     set attempts = e.attempts + 1,
         locked_until = now() + make_interval(secs => p_lease_seconds),
         lock_token = gen_random_uuid()
    from picked
   where e.id = picked.id
     and e.processed_at is null
     and e.attempts < billing_event_max_attempts()
     and (e.locked_until is null or e.locked_until < now())
  returning e.*;
end;
$$;

create function requeue_billing_event(p_id bigint)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update webhook_events
     set attempts = 0,
         error = null,
         locked_until = null,
         lock_token = null
   where id = p_id
     and provider <> 'zapi'
     and processed_at is null
     and attempts >= billing_event_max_attempts()
     and (locked_until is null or locked_until < now());
  return found;
end;
$$;

revoke all on function claim_billing_event(text, text, int) from public, anon, authenticated;
revoke all on function requeue_billing_event(bigint) from public, anon, authenticated;
grant execute on function claim_billing_event(text, text, int) to service_role;
grant execute on function requeue_billing_event(bigint) to service_role;
