-- Avalia.AI — E12v.2 (Evolution, validação): schema aditivo (§5.1/§5.2 item 3 da
-- spec etapa-e12v), canonização de telefone brasileiro + backfill e tabelas novas.
-- As RPCs ficam em 20261224000200. NENHUM chamador novo nasce nesta fatia: worker,
-- UI e webhook atuais não chamam nada daqui (o caminho Z-API segue intacto).
--
-- Segurança ao mergear (merge aplica no Supabase remoto automaticamente):
--   - só colunas anuláveis/com default, tabelas novas vazias e índices novos;
--   - backfill canônico toca apenas linhas cujo telefone muda de forma
--     (celular brasileiro antigo sem o 9º dígito); produção atual não tem
--     conexões WhatsApp e o volume de clientes/opt-outs é pequeno, sem lock longo;
--   - colisão canônica (mesmo negócio com o mesmo telefone nas duas formas) ou
--     telefone brasileiro implausível em customers/opt_outs FALHA ALTO e aborta a
--     migration inteira (transação única), em vez de fundir/apagar dado — resolução
--     é manual e anterior ao merge;
--   - índice único parcial de provider_message_id idem: duplicado histórico aborta.
--
-- Parâmetros de decisões ainda pendentes de Marlon entram como padrão conservador
-- documentado, nunca como decisão tomada: teto inicial da coorte 5 (primeiro degrau
-- de D-11/§3.2, guardado em whatsapp_cohort_config), retenções em comentários das
-- tabelas (D-13/D-14). Os demais padrões (compensação 180 dias D-9, teto diário
-- D-8, testes/dia D-10) são parâmetros das RPCs em 20261224000200.

-- ============================================================
-- 1. canonical_phone_br: forma canônica brasileira única (§4.6, emenda A4)
--    Mesma regra e mesmos vetores da função pura canonicalPhoneBR no app
--    (packages/shared). Celular antigo de 8 dígitos (6-9) ganha o 9; fixo (2-5)
--    nunca ganha; estrangeiro fica como veio; implausível vira null.
-- ============================================================
create function canonical_phone_br(p_phone text) returns text
  language plpgsql immutable parallel safe set search_path = public as $$
declare
  v_raw text := btrim(coalesce(p_phone, ''));
  v_digits text;
  v_intl boolean := false;
  v_ddd text;
  v_sub text;
begin
  if v_raw = '' then return null; end if;
  if left(v_raw, 1) = '+' then v_intl := true; end if;
  v_digits := regexp_replace(v_raw, '\D', '', 'g');
  if left(v_digits, 2) = '00' then
    v_intl := true;
    v_digits := substr(v_digits, 3);
  end if;
  if v_digits = '' then return null; end if;

  -- Entrada do dono sem código do país: DDD + assinante (10 ou 11 dígitos).
  -- Só sem marcador internacional; com '+'/'00' o número já declara o país.
  if not v_intl and char_length(v_digits) in (10, 11) then
    v_ddd := substr(v_digits, 1, 2);
    v_sub := substr(v_digits, 3);
    if v_ddd ~ '^[1-9][1-9]$' then
      if char_length(v_sub) = 9 and left(v_sub, 1) = '9' then
        return '+55' || v_ddd || v_sub;
      elsif char_length(v_sub) = 8 and left(v_sub, 1) ~ '[6-9]' then
        return '+55' || v_ddd || '9' || v_sub;
      elsif char_length(v_sub) = 8 and left(v_sub, 1) ~ '[2-5]' then
        return '+55' || v_ddd || v_sub;
      end if;
    end if;
    -- Não fecha como brasileiro local: cai para a leitura estrangeira abaixo
    -- (ex.: JID de outro país só com dígitos, 11 dígitos começando com 1).
  end if;

  -- Brasileiro com código do país: 55 + DDD + assinante (12 ou 13 dígitos).
  if left(v_digits, 2) = '55' and char_length(v_digits) in (12, 13) then
    v_ddd := substr(v_digits, 3, 2);
    v_sub := substr(v_digits, 5);
    if v_ddd !~ '^[1-9][1-9]$' then return null; end if; -- DDD 11-99, sem terminar em 0
    if char_length(v_sub) = 9 then
      -- Assinante de 9 dígitos que não começa com 9 não é forma brasileira (follow-up A4).
      if left(v_sub, 1) <> '9' then return null; end if;
      return '+55' || v_ddd || v_sub;
    end if;
    if left(v_sub, 1) ~ '[6-9]' then return '+55' || v_ddd || '9' || v_sub; end if;
    if left(v_sub, 1) ~ '[2-5]' then return '+55' || v_ddd || v_sub; end if;
    return null; -- assinante de 8 dígitos começando com 0/1 (follow-up A4)
  end if;
  if v_intl and left(v_digits, 2) = '55' then
    return null; -- declarou Brasil, mas o comprimento não fecha
  end if;

  -- Estrangeiro: E.164 como veio, sem inserir/remover dígito.
  if char_length(v_digits) between 8 and 15 and left(v_digits, 1) <> '0' then
    return '+' || v_digits;
  end if;
  return null;
end;
$$;
comment on function canonical_phone_br(text) is
  'E12v §4.6: forma canônica de identidade do telefone (celular BR antigo ganha o 9, fixo não, estrangeiro intocado, implausível null). Mesmos vetores de canonicalPhoneBR no app.';
revoke all on function canonical_phone_br(text) from public, anon, authenticated;
grant execute on function canonical_phone_br(text) to service_role;

-- ============================================================
-- 2. Backfill canônico (customers/opt_outs com conferência; demais best-effort)
-- ============================================================
do $$
begin
  if exists (select 1 from customers where canonical_phone_br(phone_e164) is null) then
    raise exception 'E12v.2: customers com telefone sem forma canônica; resolver manualmente antes do merge'
      using errcode = '23514';
  end if;
  if exists (select 1 from opt_outs where canonical_phone_br(phone_e164) is null) then
    raise exception 'E12v.2: opt_outs com telefone sem forma canônica; resolver manualmente antes do merge'
      using errcode = '23514';
  end if;
  if exists (
    select 1 from customers
     group by business_id, canonical_phone_br(phone_e164) having count(*) > 1
  ) then
    raise exception 'E12v.2: colisão canônica em customers (mesmo telefone com e sem o 9); resolver manualmente, nunca fundir sozinho'
      using errcode = '23505';
  end if;
  if exists (
    select 1 from opt_outs
     group by business_id, canonical_phone_br(phone_e164) having count(*) > 1
  ) then
    raise exception 'E12v.2: colisão canônica em opt_outs (mesmo telefone com e sem o 9); resolver manualmente'
      using errcode = '23505';
  end if;
end $$;

update customers set phone_e164 = canonical_phone_br(phone_e164)
 where phone_e164 is distinct from canonical_phone_br(phone_e164);
update opt_outs set phone_e164 = canonical_phone_br(phone_e164)
 where phone_e164 is distinct from canonical_phone_br(phone_e164);
-- Follow-up A4: destino do teste e número conectado legados também canonizam;
-- aqui sem falhar alto (campo livre do cadastro): implausível fica como está.
update businesses set owner_whatsapp_e164 = canonical_phone_br(owner_whatsapp_e164)
 where owner_whatsapp_e164 is not null
   and canonical_phone_br(owner_whatsapp_e164) is not null
   and owner_whatsapp_e164 is distinct from canonical_phone_br(owner_whatsapp_e164);
update businesses set phone_e164 = canonical_phone_br(phone_e164)
 where phone_e164 is not null
   and canonical_phone_br(phone_e164) is not null
   and phone_e164 is distinct from canonical_phone_br(phone_e164);
update whatsapp_connections set phone_e164 = canonical_phone_br(phone_e164)
 where phone_e164 is not null
   and canonical_phone_br(phone_e164) is not null
   and phone_e164 is distinct from canonical_phone_br(phone_e164);

-- Casamento canônico mesmo contra linha legada pré-backfill (register_opt_out,
-- try_begin_send): índice de expressão na forma canônica.
create index customers_business_canonical_phone_idx
  on customers (business_id, canonical_phone_br(phone_e164));
create index opt_outs_business_canonical_phone_idx
  on opt_outs (business_id, canonical_phone_br(phone_e164));

-- ============================================================
-- 3. whatsapp_connections: colunas novas (§5.1)
-- ============================================================
alter table whatsapp_connections
  add column connected_at timestamptz,
  add column first_connected_at timestamptz,
  add column last_synced_at timestamptz,
  add column last_dispatch_at timestamptz,
  add column next_allowed_send_at timestamptz,
  add column generation bigint not null default 1,
  add column dispatch_day date,
  add column dispatch_count int not null default 0,
  add column test_dispatch_day date,
  add column test_dispatch_count int not null default 0,
  add column webhook_key_version int not null default 1,
  add column risk_accepted_at timestamptz,
  add column risk_terms_version text,
  add constraint whatsapp_connections_generation_check check (generation >= 1),
  add constraint whatsapp_connections_dispatch_count_check check (dispatch_count >= 0),
  add constraint whatsapp_connections_test_dispatch_count_check check (test_dispatch_count >= 0),
  add constraint whatsapp_connections_webhook_key_version_check check (webhook_key_version >= 1);

comment on column whatsapp_connections.generation is
  'E12v §4.8: incrementa a cada troca de instância/desconectar; evento/erro de geração antiga não altera a conexão.';
comment on column whatsapp_connections.first_connected_at is
  'E12v §4.7: base do aquecimento por número; reinicia se o número conectado mudar (comparação canônica).';
comment on column whatsapp_connections.webhook_key_version is
  'E12v §4.6: versão da chave derivada do webhook, para rotação por instância.';
-- last_alert_at (existe, nunca escrito): decisão desta fatia — permanece sem uso
-- prometido; o reconciliador (E12v.4) ou passa a escrever ou a coluna sai no corte.
comment on column whatsapp_connections.last_alert_at is
  'Sem escritor hoje (nenhum alerta por e-mail existe). E12v.4 decide: reconciliador escreve ao alertar no painel ou a coluna é removida na fatia de corte.';

-- ============================================================
-- 4. messages/customers: despacho por tentativa, erro do provedor, teste anulável
-- ============================================================
alter table messages
  add column dispatch_attempt int not null default 0,
  add column send_dispatched_at timestamptz,
  add column dispatched_attempt int,
  add column provider_error_code text,
  add constraint messages_dispatch_attempt_check check (dispatch_attempt >= 0),
  add constraint messages_dispatched_attempt_check
    check (dispatched_attempt is null or dispatched_attempt >= 1);

comment on column messages.dispatch_attempt is
  'E12v §4.8: incrementado a cada claim; despacho é por tentativa (send_dispatched_at/dispatched_attempt).';
comment on column messages.provider_error_code is
  'E12v §5.1: código/motivo técnico do provedor, sem PII, para suporte e classificação.';

-- Teste RN-04 (§4.10): appointment/customer anuláveis SÓ para is_test.
alter table messages alter column appointment_id drop not null;
alter table messages alter column customer_id drop not null;
alter table messages add constraint messages_test_nullable_check
  check (is_test or (appointment_id is not null and customer_id is not null));

-- Índice único parcial do id do provedor (§4.8): duplicado histórico falha alto.
do $$
begin
  if exists (
    select 1 from messages where provider_message_id is not null
     group by business_id, provider_message_id having count(*) > 1
  ) then
    raise exception 'E12v.2: provider_message_id duplicado no mesmo negócio; conferir manualmente antes do merge'
      using errcode = '23505';
  end if;
end $$;
drop index if exists messages_provider_id;
create unique index messages_business_provider_message_uq
  on messages (business_id, provider_message_id)
  where provider_message_id is not null;

alter table customers add column whatsapp_jid text;
comment on column customers.whatsapp_jid is
  'E12v §4.6: JID aprendido quando diverge do telefone canônico (ex.: conta registrada sem o 9); destino preferencial do envio.';

-- ============================================================
-- 5. Ledger: constraint de sinal aceita 'compensate' (+1) — follow-up A2
-- ============================================================
alter table credit_ledger drop constraint credit_ledger_amount_sign;
alter table credit_ledger add constraint credit_ledger_amount_sign check (
  (entry_type in ('grant', 'refund', 'compensate') and amount > 0) or
  (entry_type = 'consume' and amount < 0) or
  (entry_type in ('expire', 'revoke') and amount <= 0)
);
-- Segunda compensação do mesmo consumo é impossível no banco (§4.8).
create unique index credit_ledger_compensate_uq
  on credit_ledger (grant_id, message_id)
  where entry_type = 'compensate' and message_id is not null;
drop index if exists credit_ledger_open_idx;
create index credit_ledger_open_idx
  on credit_ledger (message_id, grant_id)
  where entry_type in ('consume', 'refund', 'compensate');

-- ============================================================
-- 6. webhook_events: estado pending_corroboration (follow-up A2/A6-delta)
--    Falha pós-aceite aguardando corroboração independente antes de estornar:
--    result='pending_corroboration' com processed_at nulo e prazo em
--    corroborate_after (janela padrão de 15 min é parâmetro de finish_webhook_event).
-- ============================================================
alter table webhook_events add column corroborate_after timestamptz;
alter table webhook_events drop constraint webhook_events_result_check;
alter table webhook_events add constraint webhook_events_result_check
  check (result is null or result = 'pending_corroboration'
         or result ~ '^(applied|duplicate|ignored_stale|reconcile_[a-z0-9_]+|rejected_[a-z0-9_]+)$');
-- Resultado concluído exige processed_at; pending_corroboration é o único
-- resultado com processed_at nulo (vale para qualquer provider).
alter table webhook_events drop constraint webhook_events_result_processed_check;
alter table webhook_events add constraint webhook_events_result_processed_check
  check (provider not in ('asaas', 'evolution')
         or (result is null and processed_at is null)
         or (result = 'pending_corroboration' and processed_at is null)
         or (result is not null and result <> 'pending_corroboration'
             and processed_at is not null));
create index webhook_events_corroboration_idx
  on webhook_events (corroborate_after, id)
  where provider = 'evolution' and result = 'pending_corroboration' and processed_at is null;

-- ============================================================
-- 7. Tabelas novas (§5.1 + follow-ups da verificação focada)
--    Todas só service_role (RLS ligada, sem policy), exceto whatsapp_cohort,
--    em que o dono lê a própria linha.
-- ============================================================

-- Fila durável de exclusão remota + tombstone anti-backup (§4.2/§3.4).
-- Retenção do tombstone após confirmação: padrão 60 dias (D-13, pendente),
-- sempre acima da idade máxima de um backup restaurável (~35 dias).
create table whatsapp_instance_revocations (
  id uuid primary key default gen_random_uuid(),
  instance_name text not null unique,
  business_id uuid references businesses (id) on delete set null,
  token_secret_id uuid,
  reason text not null check (reason in ('owner_disconnect', 'account_deleted', 'cohort_removed', 'replaced', 'orphan')),
  status text not null default 'pending' check (status in ('pending', 'confirmed')),
  attempts int not null default 0 check (attempts >= 0),
  next_attempt_at timestamptz not null default now(),
  locked_until timestamptz,
  lock_token uuid,
  last_error text,
  created_at timestamptz not null default now(),
  confirmed_at timestamptz,
  check ((status = 'confirmed') = (confirmed_at is not null))
);
create index whatsapp_revocations_pending_idx
  on whatsapp_instance_revocations (next_attempt_at, created_at)
  where status = 'pending';
create index whatsapp_revocations_business_idx
  on whatsapp_instance_revocations (business_id) where business_id is not null;

-- Gate da coorte (§4.11): uma linha por negócio habilitado.
create table whatsapp_cohort (
  business_id uuid primary key references businesses (id) on delete cascade,
  enabled_at timestamptz not null default now(),
  enabled_by text,
  note text
);

-- Teto vigente da coorte GUARDADO no banco (follow-up A5: não depender só do
-- parâmetro do chamador). Padrão conservador: 5 = primeiro degrau de D-11/§3.2;
-- subir o degrau é ato operacional via set_whatsapp_cohort_cap, com autorização.
create table whatsapp_cohort_config (
  id boolean primary key default true check (id),
  max_cohort int not null default 5 check (max_cohort >= 0),
  updated_at timestamptz not null default now(),
  updated_by text
);
insert into whatsapp_cohort_config (id) values (true);

-- Mapa LID -> telefone canônico aprendido (§4.6). Conflito não sobrescreve:
-- fica registrado em conflict_* até resolução operacional.
create table whatsapp_lid_map (
  business_id uuid not null references businesses (id) on delete cascade,
  lid text not null,
  phone_e164 text not null,
  source text not null,
  last_seen_at timestamptz not null default now(),
  conflict_phone_e164 text,
  conflict_at timestamptz,
  primary key (business_id, lid)
);
create index whatsapp_lid_map_phone_idx on whatsapp_lid_map (business_id, phone_e164);

-- SAIR não resolvido (@lid sem telefone nem mapa, §4.6/D-14): contado, visível
-- para a operação e reprocessado quando o mapa aprender o LID (follow-up A4).
-- Retenção padrão do LID transitório: 7 dias (mesmo prazo dos pendentes, §6.2);
-- a contagem histórica vive em whatsapp_operational_counters.
create table whatsapp_unresolved_opt_outs (
  id bigint generated always as identity primary key,
  business_id uuid not null references businesses (id) on delete cascade,
  lid text not null,
  instance_name text,
  occurrences int not null default 1 check (occurrences >= 1),
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_phone_e164 text,
  check ((resolved_at is null) = (resolved_phone_e164 is null))
);
create unique index whatsapp_unresolved_opt_outs_open_uq
  on whatsapp_unresolved_opt_outs (business_id, lid) where resolved_at is null;
create index whatsapp_unresolved_opt_outs_open_idx
  on whatsapp_unresolved_opt_outs (first_seen_at) where resolved_at is null;

-- Contadores operacionais históricos (métricas que sobrevivem ao expurgo).
create table whatsapp_operational_counters (
  id boolean primary key default true check (id),
  unresolved_opt_out_total bigint not null default 0 check (unresolved_opt_out_total >= 0),
  updated_at timestamptz not null default now()
);
insert into whatsapp_operational_counters (id) values (true);

-- Par consumo perdido -> concessão de compensação (§4.8).
create table credit_compensations (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  message_id uuid references messages (id) on delete set null,
  origin_grant_id uuid not null references credit_grants (id) on delete cascade,
  compensation_grant_id uuid not null unique references credit_grants (id) on delete cascade,
  reason text,
  created_at timestamptz not null default now()
);
create unique index credit_compensations_message_origin_uq
  on credit_compensations (message_id, origin_grant_id) where message_id is not null;
create index credit_compensations_business_idx
  on credit_compensations (business_id, created_at desc);

-- ============================================================
-- 8. RLS + grants das tabelas novas (padrão do repo: partir de zero)
-- ============================================================
alter table whatsapp_instance_revocations enable row level security;
alter table whatsapp_cohort enable row level security;
alter table whatsapp_cohort_config enable row level security;
alter table whatsapp_lid_map enable row level security;
alter table whatsapp_unresolved_opt_outs enable row level security;
alter table whatsapp_operational_counters enable row level security;
alter table credit_compensations enable row level security;

-- Dono lê só a própria linha da coorte (a tela sabe se mostra o caminho de conexão).
create policy whatsapp_cohort_read on whatsapp_cohort
  for select using (business_id = my_business_id());

revoke all on whatsapp_instance_revocations, whatsapp_cohort, whatsapp_cohort_config,
  whatsapp_lid_map, whatsapp_unresolved_opt_outs, whatsapp_operational_counters,
  credit_compensations
  from public, anon, authenticated;
grant select, insert, update, delete on whatsapp_instance_revocations, whatsapp_cohort,
  whatsapp_cohort_config, whatsapp_lid_map, whatsapp_unresolved_opt_outs,
  whatsapp_operational_counters, credit_compensations
  to service_role;
grant select on whatsapp_cohort to authenticated;
grant usage, select on sequence whatsapp_unresolved_opt_outs_id_seq to service_role;

-- Métricas operacionais (contagens, sem PII) para runbook/portões D-11/D-14.
create view whatsapp_operational_metrics with (security_invoker = true) as
select
  (select count(*) from whatsapp_cohort) as cohort_enabled,
  (select max_cohort from whatsapp_cohort_config where id) as cohort_cap,
  (select count(*) from whatsapp_instance_revocations where status = 'pending') as revocations_pending,
  (select count(*) from whatsapp_instance_revocations
    where status = 'pending' and created_at < now() - interval '24 hours') as revocations_pending_over_24h,
  (select count(*) from whatsapp_unresolved_opt_outs where resolved_at is null) as unresolved_opt_outs_open,
  (select unresolved_opt_out_total from whatsapp_operational_counters where id) as unresolved_opt_outs_total,
  (select count(*) from webhook_events
    where provider = 'evolution' and result = 'pending_corroboration' and processed_at is null)
    as pending_corroboration,
  (select count(*) from whatsapp_lid_map where conflict_at is not null) as lid_map_conflicts;
revoke all on whatsapp_operational_metrics from public, anon, authenticated;
grant select on whatsapp_operational_metrics to service_role;
