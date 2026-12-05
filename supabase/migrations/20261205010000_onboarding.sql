-- Anota.Ai — onboarding do app web
-- 1. Progresso do onboarding por passo
-- 2. O usuário só pode ATUALIZAR colunas editáveis do próprio negócio (nunca inserir: o
--    negócio nasce no trigger handle_new_user; nem mexer em limite, ativação ou exclusão)
-- 3. Conexão da Z-API com o token guardado no Supabase Vault

-- ============================================================
-- 1. Progresso
-- ============================================================
alter table businesses
  add column onboarding_step smallint not null default 0
  check (onboarding_step between 0 and 4);

comment on column businesses.onboarding_step is
  'Último passo do onboarding concluído (0 = nenhum, 4 = todos). Conclusão final em onboarding_completed_at.';

-- ============================================================
-- 2. Privilégios do usuário logado sobre businesses
-- ============================================================
revoke insert, update, delete on businesses from anon, authenticated;
grant update (
  name,
  segment,
  city,
  state,
  phone_e164,
  owner_whatsapp_e164,
  google_place_id,
  google_place_name,
  google_address,
  review_url,
  delay_minutes,
  send_window_start,
  send_window_end,
  send_weekdays,
  default_service_time,
  onboarding_step,
  onboarding_completed_at,
  terms_version,
  terms_accepted_at
) on businesses to authenticated;

-- ============================================================
-- 3. Conexão do WhatsApp (Z-API: ID da instância + token)
-- ============================================================
-- O token nunca fica em texto puro em whatsapp_connections: vai para o Vault.
-- whatsapp_connections continua só-leitura para o usuário; a escrita passa por esta função.
create function connect_whatsapp(p_instance_id text, p_token text) returns void
  language plpgsql security definer set search_path = public as $$
declare
  v_business uuid := my_business_id();
  v_secret uuid;
begin
  if v_business is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  if p_instance_id is null or p_instance_id !~ '^[A-Za-z0-9_-]{8,64}$' then
    raise exception 'invalid_instance_id' using errcode = '22023';
  end if;
  if p_token is null or p_token !~ '^[A-Za-z0-9_-]{8,255}$' then
    raise exception 'invalid_token' using errcode = '22023';
  end if;

  select instance_token_secret_id into v_secret
  from whatsapp_connections
  where business_id = v_business;

  if v_secret is null then
    v_secret := vault.create_secret(p_token, 'zapi_token_' || v_business::text, 'Token Z-API do negócio');
  else
    perform vault.update_secret(v_secret, p_token);
  end if;

  insert into whatsapp_connections (business_id, provider, instance_id, instance_token_secret_id, status)
  values (v_business, 'zapi', p_instance_id, v_secret, 'pending_qr')
  on conflict (business_id) do update
    set instance_id = excluded.instance_id,
        instance_token_secret_id = excluded.instance_token_secret_id,
        status = 'pending_qr',
        status_changed_at = now();
end;
$$;

revoke all on function connect_whatsapp(text, text) from public, anon;
grant execute on function connect_whatsapp(text, text) to authenticated;
