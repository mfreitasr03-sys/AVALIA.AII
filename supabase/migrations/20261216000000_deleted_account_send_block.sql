-- Anota.Ai — conta excluída não envia (E2.1, follow-up M1 da auditoria da E2)
--
-- A E2 criou o escritor de businesses.deleted_at (action deleteAccount), mas o worker roda como
-- service_role (a RLS não o protege) e nem claim_due_messages nem claim_message consultavam
-- deleted_at: as mensagens agendadas de um negócio excluído continuavam sendo reservadas e
-- enviadas durante os 30 dias até a purga. Esta migration fecha as duas únicas portas de
-- reserva (são as únicas funções que gravam status = 'sending' — conferido em todas as
-- migrations), mantendo assinaturas e retornos idênticos aos de 20261207000300.
--
-- Destino das mensagens já agendadas de uma conta excluída (decisão registrada): elas
-- simplesmente NUNCA são reservadas — permanecem no status atual, invisíveis ao dono (a RLS
-- corta o acesso no ato da exclusão) e sem nenhum outro leitor, até purge_deleted_accounts
-- (E2) apagá-las junto com os demais dados da conta ao fim dos 30 dias, em qualquer status.
-- Não se marca status terminal aqui: nenhum status existente descreve "conta excluída"
-- (skipped_* são decisões sobre a mensagem/cliente, não sobre a conta) e criar um novo só
-- para uma fila que ninguém lê poluiria a máquina de estados da spec sem mudar comportamento.
-- A borda restante — mensagem já reservada ('sending') no instante da exclusão — é coberta
-- pela segunda barreira no worker (lib/sending/worker.ts): ao carregar um negócio com
-- deleted_at, ele não envia e marca a mensagem como 'canceled'.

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
      -- E2.1: negócio excluído pelo dono não entra na fila de envio
      and exists (select 1 from businesses b
                   where b.id = messages.business_id and b.deleted_at is null)
  ),
  picked as (
    select m.id
    from messages m
    join ranked r on r.id = m.id
    where r.rn = 1
      and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'paused_quota')
      and m.scheduled_for <= now()
      and not m.is_test
      and exists (select 1 from businesses b
                   where b.id = m.business_id and b.deleted_at is null)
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
revoke all on function claim_due_messages(int) from public, anon, authenticated;
grant execute on function claim_due_messages(int) to service_role;

create or replace function claim_message(p_message_id uuid, p_business_id uuid, p_confirm_uncertain boolean default false)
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
     -- E2.1: "Disparar agora" e reenvio de incerto também não reservam mensagem de conta excluída
     and exists (select 1 from businesses b
                  where b.id = p_business_id and b.deleted_at is null)
  returning *
$$;
revoke all on function claim_message(uuid, uuid, boolean) from public, anon, authenticated;
grant execute on function claim_message(uuid, uuid, boolean) to service_role;
