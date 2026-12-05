-- Anota.Ai — schema inicial do MVP
-- Ver docs/data-model.md e docs/spec.md (códigos RN-xx)

-- ============================================================
-- Tipos
-- ============================================================
create type segment_t as enum ('salao', 'barbearia', 'estetica', 'odontologia', 'outro');
create type wa_provider_t as enum ('zapi', 'meta_cloud');
create type wa_status_t as enum ('pending_qr', 'connected', 'disconnected', 'banned');
create type appt_source_t as enum ('manual', 'csv', 'test');
create type consent_source_t as enum ('manual', 'csv_declaration', 'test');
create type opt_out_source_t as enum ('whatsapp_reply', 'link', 'owner');
create type msg_status_t as enum (
  'scheduled',
  'waiting_connection',
  'paused_billing',
  'sending',
  'sent',
  'failed',
  'canceled',
  'skipped_duplicate',
  'skipped_opt_out',
  'skipped_stale',
  'skipped_no_consent',
  'skipped_quota'
);
create type sub_status_t as enum ('trialing', 'active', 'past_due', 'expired', 'canceled');
create type plan_t as enum ('monthly', 'annual');

-- ============================================================
-- Tabelas
-- ============================================================
create table businesses (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null unique references auth.users (id) on delete cascade,
  name text not null check (char_length(name) between 2 and 60),
  segment segment_t not null default 'outro',
  city text,
  state char(2),
  phone_e164 text,
  owner_whatsapp_e164 text,
  google_place_id text,
  google_place_name text,
  google_address text,
  review_url text,
  delay_minutes int not null default 120 check (delay_minutes between 60 and 2880),
  send_window_start time not null default '09:00',
  send_window_end time not null default '20:00',
  send_weekdays smallint[] not null default '{1,2,3,4,5,6}', -- 0 = domingo
  default_service_time time not null default '18:00',
  timezone text not null default 'America/Sao_Paulo',
  monthly_send_limit int not null default 500,
  onboarding_completed_at timestamptz,
  activated_at timestamptz,
  terms_version text,          -- preenchido no cadastro (metadata) ou no onboarding (login Google)
  terms_accepted_at timestamptz,
  created_at timestamptz not null default now(),
  deleted_at timestamptz,
  check (send_window_start < send_window_end)
);

create table whatsapp_connections (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null unique references businesses (id) on delete cascade,
  provider wa_provider_t not null default 'zapi',
  instance_id text not null unique,
  instance_token_secret_id uuid, -- referência ao segredo no Supabase Vault
  phone_e164 text,
  status wa_status_t not null default 'pending_qr',
  status_changed_at timestamptz not null default now(),
  last_alert_at timestamptz,
  created_at timestamptz not null default now()
);

create table templates (
  id uuid primary key default gen_random_uuid(),
  business_id uuid references businesses (id) on delete cascade, -- null = preset global
  segment segment_t,
  name text not null,
  body text not null check (
    char_length(body) <= 600 and position('{link_avaliacao}' in body) > 0
  ),
  is_active boolean not null default false,
  updated_at timestamptz not null default now(),
  check (business_id is not null or is_active = false)
);
create unique index templates_one_active on templates (business_id) where is_active;

create table customers (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  name text not null check (char_length(name) between 2 and 60),
  phone_e164 text not null check (phone_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  consent_at timestamptz,
  consent_source consent_source_t,
  created_at timestamptz not null default now(),
  unique (business_id, phone_e164),
  check ((consent_at is null) = (consent_source is null))
);

create table csv_imports (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  filename text not null,
  total_rows int not null default 0,
  valid_rows int not null default 0,
  error_rows int not null default 0,
  duplicate_rows int not null default 0,
  errors jsonb not null default '[]', -- [{ "linha": 4, "motivo": "telefone inválido" }]
  consent_declared_at timestamptz,
  confirmed_at timestamptz,
  created_at timestamptz not null default now()
);

create table appointments (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  customer_id uuid not null references customers (id) on delete cascade,
  served_at timestamptz not null,
  source appt_source_t not null default 'manual',
  csv_import_id uuid references csv_imports (id) on delete set null,
  created_at timestamptz not null default now()
);
create index appointments_business_served on appointments (business_id, served_at desc);

create table messages (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  appointment_id uuid not null unique references appointments (id) on delete cascade,
  customer_id uuid not null references customers (id) on delete cascade,
  template_id uuid references templates (id) on delete set null,
  status msg_status_t not null default 'scheduled',
  scheduled_for timestamptz not null,
  token text not null unique check (token ~ '^[A-Za-z0-9]{8}$'), -- link curto /r/{token}
  attempts smallint not null default 0,
  next_attempt_at timestamptz,
  failed_reason text,
  provider_message_id text,
  sent_at timestamptz,
  delivered_at timestamptz,
  read_at timestamptz,
  first_clicked_at timestamptz,
  click_count int not null default 0,
  reviewed_marked_at timestamptz, -- marcação manual do dono
  is_test boolean not null default false,
  created_at timestamptz not null default now()
  -- sem coluna de conteúdo: o texto não é armazenado (LGPD)
);
create index messages_queue on messages (scheduled_for)
  where status in ('scheduled', 'waiting_connection', 'paused_billing');
create index messages_business_created on messages (business_id, created_at desc);
create index messages_business_sent on messages (business_id, sent_at)
  where status = 'sent' and not is_test;
create index messages_customer_sent on messages (customer_id, sent_at desc);
create index messages_provider_id on messages (provider_message_id);

create table click_events (
  id bigint generated always as identity primary key,
  message_id uuid not null references messages (id) on delete cascade,
  business_id uuid not null references businesses (id) on delete cascade,
  clicked_at timestamptz not null default now(),
  user_agent text,
  ip_hash text,
  is_bot boolean not null default false
);
create index click_events_message on click_events (message_id);
create index click_events_clicked_at on click_events (clicked_at);

create table review_snapshots (
  id bigint generated always as identity primary key,
  business_id uuid not null references businesses (id) on delete cascade,
  snapshot_date date not null,
  total_reviews int not null check (total_reviews >= 0),
  rating numeric(2, 1),
  created_at timestamptz not null default now(),
  unique (business_id, snapshot_date)
);

create table opt_outs (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  phone_e164 text not null,
  source opt_out_source_t not null,
  created_at timestamptz not null default now(),
  unique (business_id, phone_e164)
);

create table subscriptions (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null unique references businesses (id) on delete cascade,
  status sub_status_t not null default 'trialing',
  plan plan_t,
  trial_ends_at timestamptz not null,
  current_period_end timestamptz,
  billing_provider text not null default 'stripe',
  provider_customer_id text unique,
  provider_subscription_id text unique,
  canceled_at timestamptz,
  updated_at timestamptz not null default now()
);

create table webhook_events (
  id bigint generated always as identity primary key,
  provider text not null, -- 'stripe' | 'zapi'
  external_id text not null,
  event_type text not null,
  payload jsonb not null,
  processed_at timestamptz,
  error text,
  created_at timestamptz not null default now(),
  unique (provider, external_id)
);

-- ============================================================
-- Funções auxiliares
-- ============================================================

-- Negócio do usuário logado (usado nas policies de RLS)
create function my_business_id() returns uuid
  language sql stable security definer set search_path = public as $$
  select id from businesses where owner_id = auth.uid() and deleted_at is null
$$;

-- RN-01: cria a assinatura em trial junto com o negócio
create function create_trial_subscription() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  insert into subscriptions (business_id, status, trial_ends_at)
  values (new.id, 'trialing', now() + interval '7 days');
  return new;
end;
$$;
create trigger businesses_create_trial
  after insert on businesses
  for each row execute function create_trial_subscription();

-- RN-01: todo signup (e-mail ou Google) cria o negócio, e o trigger acima cria o trial.
-- Lê do raw_user_meta_data enviado pelo cadastro: business_name, owner_whatsapp,
-- terms_version, terms_accepted_at. Sem nome válido, usa 'Meu negócio' (ajustado no onboarding).
create function handle_new_user() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_name text := left(btrim(coalesce(meta ->> 'business_name', '')), 60);
begin
  if char_length(v_name) < 2 then
    v_name := 'Meu negócio';
  end if;

  insert into businesses (owner_id, name, owner_whatsapp_e164, terms_version, terms_accepted_at)
  values (
    new.id,
    v_name,
    nullif(meta ->> 'owner_whatsapp', ''),
    nullif(meta ->> 'terms_version', ''),
    case when meta ? 'terms_accepted_at' then (meta ->> 'terms_accepted_at')::timestamptz end
  );
  return new;
end;
$$;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function handle_new_user();

-- RN-18: mensagens enviadas no mês corrente (fuso do negócio), sem testes
create function sent_this_month(p_business_id uuid) returns int
  language sql stable security definer set search_path = public as $$
  select count(*)::int
  from messages m
  join businesses b on b.id = m.business_id
  where m.business_id = p_business_id
    and m.status = 'sent'
    and not m.is_test
    and m.sent_at >= date_trunc('month', now() at time zone b.timezone) at time zone b.timezone
$$;

-- ============================================================
-- Row Level Security
-- ============================================================
alter table businesses enable row level security;
create policy businesses_owner on businesses
  for all using (owner_id = auth.uid()) with check (owner_id = auth.uid());

alter table whatsapp_connections enable row level security;
create policy whatsapp_connections_read on whatsapp_connections
  for select using (business_id = my_business_id());
-- escrita só pelo service role (integração Z-API)

alter table templates enable row level security;
create policy templates_read on templates
  for select using (business_id is null or business_id = my_business_id());
create policy templates_write on templates
  for all using (business_id = my_business_id()) with check (business_id = my_business_id());

alter table customers enable row level security;
create policy customers_tenant on customers
  for all using (business_id = my_business_id()) with check (business_id = my_business_id());

alter table csv_imports enable row level security;
create policy csv_imports_tenant on csv_imports
  for all using (business_id = my_business_id()) with check (business_id = my_business_id());

alter table appointments enable row level security;
create policy appointments_tenant on appointments
  for all using (business_id = my_business_id()) with check (business_id = my_business_id());

alter table messages enable row level security;
create policy messages_read on messages
  for select using (business_id = my_business_id());
-- criação, envio e mudança de status passam pelo servidor (service role),
-- para que as regras RN-08 a RN-18 não possam ser contornadas pelo cliente

alter table click_events enable row level security;
create policy click_events_read on click_events
  for select using (business_id = my_business_id());

alter table review_snapshots enable row level security;
create policy review_snapshots_read on review_snapshots
  for select using (business_id = my_business_id());

alter table opt_outs enable row level security;
create policy opt_outs_read on opt_outs
  for select using (business_id = my_business_id());

alter table subscriptions enable row level security;
create policy subscriptions_read on subscriptions
  for select using (business_id = my_business_id());

alter table webhook_events enable row level security;
-- sem policies: acesso só pelo service role

-- ============================================================
-- Presets globais de template (texto em docs/templates-whatsapp.md)
-- ============================================================
insert into templates (business_id, segment, name, body) values
(null, 'salao', 'Salão de beleza',
 'Oi, {nome_cliente}! Aqui é do {nome_negocio} 💇‍♀️ Foi um prazer te receber hoje!

Se puder, conta pra gente como foi a sua experiência no Google? Leva menos de 1 minuto e ajuda muito o nosso salão:
{link_avaliacao}

Obrigada pelo carinho! 💛'),
(null, 'barbearia', 'Barbearia',
 'Fala, {nome_cliente}! Aqui é da {nome_negocio} 💈 Valeu pela visita hoje!

Conta pra gente o que achou do corte lá no Google? É rapidinho e ajuda demais a barbearia:
{link_avaliacao}

Tamo junto! 👊'),
(null, 'estetica', 'Clínica de estética e odontologia',
 'Olá, {nome_cliente}! Aqui é da {nome_negocio}. Agradecemos por confiar em nosso atendimento hoje.

Sua opinião é muito importante para nós. Poderia avaliar sua experiência no Google? Leva menos de 1 minuto:
{link_avaliacao}

Obrigado e até a próxima! ✨');
