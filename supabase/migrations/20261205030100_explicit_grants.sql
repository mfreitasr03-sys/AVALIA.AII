-- Anota.Ai — privilégios explícitos para a Data API do Supabase
--
-- Desde 30/10/2026 (changelog 45329), tabelas, sequências e funções novas no schema public não
-- recebem grants automáticos para anon, authenticated e service_role. Sem esta migração, o app
-- recebe "permission denied" em toda leitura e escrita, inclusive com o service role.
--
-- Princípio do menor privilégio: parte de zero e concede só o que o app usa.
-- RLS continua valendo para authenticated (filtra as linhas); o GRANT decide o que é possível.
-- Ao criar tabela ou função nova, conceda os privilégios dela na mesma migração.

grant usage on schema public to anon, authenticated, service_role;

-- ============================================================
-- 1. Ponto de partida conhecido: nenhum privilégio para os papéis da API
-- ============================================================
revoke all on all tables in schema public from anon, authenticated, service_role;
revoke all on all sequences in schema public from anon, authenticated, service_role;
revoke execute on all functions in schema public from public, anon, authenticated, service_role;

-- ============================================================
-- 2. service_role — servidor (worker, webhooks, Server Actions com o client admin)
-- ============================================================
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- ============================================================
-- 3. authenticated — sessão do dono do negócio (RLS restringe ao próprio negócio)
-- ============================================================
-- Leitura das telas
grant select on
  businesses,
  subscriptions,
  whatsapp_connections,
  templates,
  customers,
  appointments,
  messages,
  click_events,
  review_snapshots,
  opt_outs,
  csv_imports
to authenticated;

-- businesses: só UPDATE nas colunas editáveis (sem INSERT: o negócio nasce no trigger de signup;
-- sem limite mensal, ativação ou exclusão)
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

-- templates: mensagem do onboarding e das configurações
grant insert, update on templates to authenticated;

-- customers: exclusão de dados do titular (LGPD). Atendimentos, mensagens e cliques saem em cascata.
grant delete on customers to authenticated;

-- anon: nenhum acesso a tabelas. webhook_events: só service_role.

-- ============================================================
-- 4. Funções: só quem precisa executa
-- (handle_new_user e create_trial_subscription são funções de trigger: não precisam de EXECUTE)
-- ============================================================
grant execute on function my_business_id() to authenticated, service_role; -- usada nas políticas de RLS
grant execute on function connect_whatsapp(text, text) to authenticated;
grant execute on function sent_this_month(uuid) to service_role;
grant execute on function get_whatsapp_credentials(uuid) to service_role;
grant execute on function claim_due_messages(int) to service_role;
grant execute on function claim_message(uuid, uuid) to service_role;
grant execute on function register_click(text, text, text, boolean) to service_role;
grant execute on function register_opt_out(uuid, text, opt_out_source_t) to service_role;
