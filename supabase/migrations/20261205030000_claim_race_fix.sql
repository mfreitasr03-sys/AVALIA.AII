-- Anota.Ai — corrige corrida na reserva da fila (envio duplicado)
--
-- Problema: o filtro de status ficava só no CTE "ranked", que lê o snapshot do início da consulta.
-- Se outra reserva (outro cron ou "Disparar agora") confirmasse a mesma mensagem entre o snapshot
-- e o FOR UPDATE, o Postgres revalidava a linha nova só com "rn = 1" e a reservava de novo.
--
-- Correção: repetir as condições sobre a própria linha travada (m) no SELECT ... FOR UPDATE e no
-- UPDATE. Em READ COMMITTED o Postgres reavalia essas condições contra a versão mais recente da
-- linha; se ela já virou 'sending' (ou qualquer outro status), fica de fora.

create or replace function claim_due_messages(p_limit int default 50)
  returns setof messages
  language plpgsql security definer set search_path = public as $$
begin
  update messages
     set status = 'failed',
         failed_reason = 'Envio interrompido. Confira no WhatsApp e use "Disparar agora" se não chegou.'
   where status = 'sending'
     and claimed_at < now() - interval '10 minutes';

  return query
  with ranked as (
    select id,
           row_number() over (partition by business_id order by scheduled_for, created_at) as rn
    from messages
    where status in ('scheduled', 'waiting_connection', 'paused_billing')
      and scheduled_for <= now()
      and not is_test
  ),
  picked as (
    select m.id
    from messages m
    join ranked r on r.id = m.id
    where r.rn = 1
      -- revalidadas contra a versão mais recente da linha ao travar
      and m.status in ('scheduled', 'waiting_connection', 'paused_billing')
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
     and m.status in ('scheduled', 'waiting_connection', 'paused_billing')
  returning m.*;
end;
$$;
