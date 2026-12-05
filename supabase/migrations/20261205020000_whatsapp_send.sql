-- Anota.Ai — envio pelo WhatsApp (Z-API), rastreio de clique e fila do worker
-- Funções desta migração rodam só com o service role (servidor), nunca pelo navegador.

-- ============================================================
-- Conexão: estado de erro e último erro
-- pending_qr → connected → (disconnected | error) → pending_qr (reconectar)
-- ============================================================
alter type wa_status_t add value if not exists 'error';

alter table whatsapp_connections
  add column last_error text,
  add column webhooks_registered_at timestamptz;

-- ============================================================
-- Fila: quando o worker reservou a mensagem
-- ============================================================
alter table messages add column claimed_at timestamptz;

-- ============================================================
-- Credenciais da Z-API (token lido do Vault)
-- ============================================================
create function get_whatsapp_credentials(p_business_id uuid)
  returns table (instance_id text, token text)
  language sql stable security definer set search_path = public as $$
  select wc.instance_id, ds.decrypted_secret
  from whatsapp_connections wc
  join vault.decrypted_secrets ds on ds.id = wc.instance_token_secret_id
  where wc.business_id = p_business_id
$$;
revoke all on function get_whatsapp_credentials(uuid) from public, anon, authenticated;
grant execute on function get_whatsapp_credentials(uuid) to service_role;

-- ============================================================
-- Reserva de mensagens vencidas para o worker
-- - no máximo 1 por negócio por execução (ritmo anti-bloqueio, RN-11)
-- - FOR UPDATE SKIP LOCKED: duas execuções simultâneas nunca pegam a mesma mensagem
-- - mensagem presa em 'sending' há mais de 10 min vira 'failed' (não reenvia sozinha,
--   porque a Z-API pode ter entregue antes de o worker cair)
-- ============================================================
create function claim_due_messages(p_limit int default 50)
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
    order by m.scheduled_for
    limit p_limit
    for update of m skip locked
  )
  update messages m
     set status = 'sending',
         claimed_at = now()
    from picked
   where m.id = picked.id
  returning m.*;
end;
$$;
revoke all on function claim_due_messages(int) from public, anon, authenticated;
grant execute on function claim_due_messages(int) to service_role;

-- Reserva de uma mensagem específica ("Disparar agora"), já validada como do negócio
create function claim_message(p_message_id uuid, p_business_id uuid)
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
     and status in ('scheduled', 'waiting_connection', 'paused_billing', 'failed', 'skipped_quota')
  returning *
$$;
revoke all on function claim_message(uuid, uuid) from public, anon, authenticated;
grant execute on function claim_message(uuid, uuid) to service_role;

-- ============================================================
-- Clique no link curto (RN-10): grava o evento e devolve o destino
-- ============================================================
create function register_click(p_token text, p_user_agent text, p_ip_hash text, p_is_bot boolean)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  v_message_id uuid;
  v_business_id uuid;
  v_url text;
begin
  select m.id, m.business_id, b.review_url
    into v_message_id, v_business_id, v_url
  from messages m
  join businesses b on b.id = m.business_id
  where m.token = p_token;

  if v_message_id is null then
    return null;
  end if;

  insert into click_events (message_id, business_id, user_agent, ip_hash, is_bot)
  values (v_message_id, v_business_id, left(p_user_agent, 500), p_ip_hash, p_is_bot);

  if not p_is_bot then
    update messages
       set click_count = click_count + 1,
           first_clicked_at = coalesce(first_clicked_at, now())
     where id = v_message_id;
  end if;

  return v_url;
end;
$$;
revoke all on function register_click(text, text, text, boolean) from public, anon, authenticated;
grant execute on function register_click(text, text, text, boolean) to service_role;

-- ============================================================
-- Descadastro por resposta no WhatsApp (RN-12)
-- ============================================================
create function register_opt_out(p_business_id uuid, p_phone_e164 text, p_source opt_out_source_t)
  returns int
  language plpgsql security definer set search_path = public as $$
declare
  v_cancelled int;
begin
  insert into opt_outs (business_id, phone_e164, source)
  values (p_business_id, p_phone_e164, p_source)
  on conflict (business_id, phone_e164) do nothing;

  update messages m
     set status = 'skipped_opt_out',
         failed_reason = 'Cliente pediu para não receber mensagens.'
    from customers c
   where c.id = m.customer_id
     and m.business_id = p_business_id
     and c.phone_e164 = p_phone_e164
     and m.status in ('scheduled', 'waiting_connection', 'paused_billing', 'failed', 'skipped_quota');
  get diagnostics v_cancelled = row_count;
  return v_cancelled;
end;
$$;
revoke all on function register_opt_out(uuid, text, opt_out_source_t) from public, anon, authenticated;
grant execute on function register_opt_out(uuid, text, opt_out_source_t) to service_role;
