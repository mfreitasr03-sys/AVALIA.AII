-- Anota.Ai — limpeza LGPD (etapa E2): purga de contas excluídas e de mensagens descartadas.
--
-- 1. businesses.purged_at: marca quando a purga da conta foi concluída (a linha é anonimizada,
--    não apagada — ver o item 2). Sem a marca, a varredura não distingue "aguardando purga" de
--    "já purgado" e a idempotência dependeria de contar linhas apagadas.
-- 2. purge_deleted_accounts(max_accounts): negócios com deleted_at há mais de 30 dias
--    (spec T06: "excluir conta (apaga todos os dados em até 30 dias)"; data-model: deleted_at
--    "apagar em 30 dias") têm os dados pessoais apagados em lote, com teto de contas por execução:
--      APAGA: click_events, messages, appointments, customers, csv_imports, review_snapshots,
--             templates do negócio, whatsapp_connections.
--      PRESERVA: opt_outs (o descadastro continua valendo — RN-12/data-model: o opt-out sobrevive
--             à exclusão), payments, credit_grants, credit_ledger, subscriptions,
--             billing_subscriptions, subscription_plan_changes(_ops) — histórico
--             financeiro/legal. credit_ledger.message_id vira nulo pela FK (on delete set null)
--             e o lançamento financeiro permanece, como o data-model já previa.
--    A linha de businesses NÃO é apagada: payments, credit_grants, credit_ledger, subscriptions,
--    billing_* e os próprios opt_outs referenciam businesses com ON DELETE CASCADE — apagar a
--    linha destruiria justamente o que deve ser preservado. Em vez disso, a linha é anonimizada
--    (nome substituído, contatos e dados do Google limpos) e marcada com purged_at. owner_id é
--    mantido: é a chave pseudônima que liga os registros financeiros preservados (não pode ser
--    nulo — FK única para auth.users); apagar o usuário em auth.users cascatearia para
--    businesses e destruiria o histórico financeiro, por isso a exclusão da identidade de
--    login é passo operacional separado, fora desta função (ver relatório da E2).
-- 3. purge_stale_messages(batch): apaga em lotes as mensagens em skipped_stale (status final)
--    com created_at há mais de 90 dias. A spec não define prazo de retenção para a mensagem
--    descartada (o "> 72h" da RN-07/RN-14 é quando ela vira skipped_stale, não retenção);
--    os 90 dias seguem o espírito da retenção já vigente no produto (click_events, spec §4.4) —
--    decisão técnica registrada no relatório da E2, não regra da spec. O texto da mensagem nunca
--    foi armazenado; o que sai é o registro operacional (token, datas, status). Lançamentos do
--    credit_ledger ligados viram message_id nulo (FK) e permanecem.
-- Agendamento diário: supabase/cron/schedule-cleanup.sql (não é migração; roda no SQL Editor).
-- Nada aqui é executado remotamente por esta etapa.

-- ============================================================
-- 1. Marca de purga concluída
-- ============================================================
alter table businesses add column purged_at timestamptz;

comment on column businesses.purged_at is
  'E2/LGPD: quando purge_deleted_accounts concluiu a purga desta conta excluída (linha anonimizada, não apagada).';

create index businesses_pending_purge on businesses (deleted_at)
  where deleted_at is not null and purged_at is null;

-- ============================================================
-- 2. Purga de contas excluídas há mais de 30 dias
-- ============================================================
create function purge_deleted_accounts(p_max_accounts int default 100)
  returns table (
    accounts_purged int,
    customers_deleted bigint,
    appointments_deleted bigint,
    messages_deleted bigint,
    click_events_deleted bigint,
    imports_deleted bigint,
    snapshots_deleted bigint,
    templates_deleted bigint,
    connections_deleted bigint
  )
  language plpgsql security definer set search_path = public as $$
declare
  target uuid;
  n bigint;
  v_accounts int := 0;
  v_customers bigint := 0;
  v_appointments bigint := 0;
  v_messages bigint := 0;
  v_clicks bigint := 0;
  v_imports bigint := 0;
  v_snapshots bigint := 0;
  v_templates bigint := 0;
  v_connections bigint := 0;
begin
  if p_max_accounts is null or p_max_accounts < 1 or p_max_accounts > 1000 then
    raise exception 'p_max_accounts deve estar entre 1 e 1000' using errcode = '22023';
  end if;

  -- Teto por execução: no máximo p_max_accounts contas (as excluídas há mais tempo primeiro);
  -- o restante sai na próxima execução. purged_at nulo = ainda não purgada (idempotência).
  for target in
    select id from businesses
     where deleted_at < now() - interval '30 days' and purged_at is null
     order by deleted_at, id
     limit p_max_accounts
  loop
    delete from click_events where business_id = target;
    get diagnostics n = row_count; v_clicks := v_clicks + n;

    delete from messages where business_id = target;
    get diagnostics n = row_count; v_messages := v_messages + n;

    delete from appointments where business_id = target;
    get diagnostics n = row_count; v_appointments := v_appointments + n;

    delete from customers where business_id = target;
    get diagnostics n = row_count; v_customers := v_customers + n;

    delete from csv_imports where business_id = target;
    get diagnostics n = row_count; v_imports := v_imports + n;

    delete from review_snapshots where business_id = target;
    get diagnostics n = row_count; v_snapshots := v_snapshots + n;

    -- Só os templates do negócio; os presets globais têm business_id nulo e ficam.
    delete from templates where business_id = target;
    get diagnostics n = row_count; v_templates := v_templates + n;

    delete from whatsapp_connections where business_id = target;
    get diagnostics n = row_count; v_connections := v_connections + n;

    -- Anonimização (a linha fica: é a âncora dos registros preservados — ver o cabeçalho).
    update businesses
       set name = 'Conta excluída',
           city = null,
           state = null,
           phone_e164 = null,
           owner_whatsapp_e164 = null,
           google_place_id = null,
           google_place_name = null,
           google_address = null,
           review_url = null,
           purged_at = now()
     where id = target;

    v_accounts := v_accounts + 1;
  end loop;

  return query select v_accounts, v_customers, v_appointments, v_messages, v_clicks,
                      v_imports, v_snapshots, v_templates, v_connections;
end;
$$;

revoke all on function purge_deleted_accounts(int) from public, anon, authenticated;
grant execute on function purge_deleted_accounts(int) to service_role;

-- ============================================================
-- 3. Expurgo de mensagens descartadas (skipped_stale) antigas
-- ============================================================
create function purge_stale_messages(p_batch int default 10000)
  returns bigint
  language plpgsql security definer set search_path = public as $$
declare
  total bigint := 0;
  n int;
  rounds int := 0;
begin
  if p_batch is null or p_batch < 1 or p_batch > 100000 then
    raise exception 'p_batch deve estar entre 1 e 100000' using errcode = '22023';
  end if;
  loop
    delete from messages
     where id in (select id from messages
                   where status = 'skipped_stale' and created_at < now() - interval '90 days'
                   order by id limit p_batch);
    get diagnostics n = row_count;
    total := total + n;
    rounds := rounds + 1;
    exit when n < p_batch or rounds >= 100; -- teto por execução; o restante sai na próxima
  end loop;
  return total;
end;
$$;

revoke all on function purge_stale_messages(int) from public, anon, authenticated;
grant execute on function purge_stale_messages(int) to service_role;
