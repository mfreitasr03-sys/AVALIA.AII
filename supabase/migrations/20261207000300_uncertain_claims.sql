-- Anota.Ai — envio incerto não é reenviado sem confirmação (PR B, parte 4)
--
-- send_uncertain = a mensagem pode ter sido aceita pela Z-API (resposta perdida ou processo interrompido).
--   - a limpeza de mensagens presas em 'sending' há > 10 min passa a marcá-las como send_uncertain
--   - o cron nunca reserva send_uncertain
--   - claim_message ("Disparar agora") só reserva send_uncertain com p_confirm_uncertain = true
-- O crédito reservado continua consumido; o reenvio confirmado reaproveita a reserva (reserve_credit
-- devolve already_reserved).

create or replace function claim_due_messages(p_limit int default 50)
  returns setof messages
  language plpgsql security definer set search_path = public as $$
begin
  update messages
     set status = 'send_uncertain',
         failed_reason = 'Envio interrompido: a mensagem pode ter sido entregue. Confira no WhatsApp antes de reenviar.'
   where status = 'sending'
     and claimed_at < now() - interval '10 minutes';

  return query
  with ranked as (
    select id,
           row_number() over (partition by business_id order by scheduled_for, created_at) as rn
    from messages
    where status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
      and scheduled_for <= now()
      and not is_test
  ),
  picked as (
    select m.id
    from messages m
    join ranked r on r.id = m.id
    where r.rn = 1
      and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
      and m.scheduled_for <= now()
      and not m.is_test
    order by m.scheduled_for
    limit p_limit
    for update of m skip locked
  )
  update messages m
     set status = 'sending',
         claimed_at = now()
    from picked
   where m.id = picked.id
     and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
  returning m.*;
end;
$$;

drop function claim_message(uuid, uuid);
create function claim_message(p_message_id uuid, p_business_id uuid, p_confirm_uncertain boolean default false)
  returns setof messages
  language sql security definer set search_path = public as $$
  update messages
     set status = 'sending',
         claimed_at = now(),
         attempts = 0,
         scheduled_for = now(),
         failed_reason = null
   where id = p_message_id
     and business_id = p_business_id
     and (
       status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota', 'failed', 'skipped_quota')
       or (status = 'send_uncertain' and p_confirm_uncertain)
     )
  returning *
$$;
revoke all on function claim_message(uuid, uuid, boolean) from public, anon, authenticated;
grant execute on function claim_message(uuid, uuid, boolean) to service_role;
