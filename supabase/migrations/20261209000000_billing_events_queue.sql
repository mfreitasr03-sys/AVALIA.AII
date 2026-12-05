-- Anota.Ai — fila de eventos financeiros em webhook_events (C3a)
--
-- Prepara o processamento recuperável dos eventos do provedor de pagamento (Asaas). O webhook (C3c) e o
-- job de recuperação (C3d) usam estas funções; nenhum dos dois existe ainda.
--
-- Estados de um evento financeiro (derivados, sem coluna própria):
--   concluído               processed_at preenchido e result applied | duplicate | ignored_stale
--   pendente de conciliação processed_at preenchido, result reconcile_* | rejected_*, resolved_at nulo
--   conciliado              idem, com resolved_at preenchido (só por ação humana, nunca por tentativa)
--   falha recuperável       processed_at nulo e attempts < limite (error guarda o último motivo técnico)
--   esgotado                processed_at nulo e attempts >= limite: não é mais reservado; fica destacado
--
-- payload continua sendo só metadados mínimos (o webhook nunca grava o corpo bruto do provedor).
-- Convenção para a C3c: o id do pagamento no provedor vai em payload->>'payment_id'.

-- ============================================================
-- Colunas
-- ============================================================
alter table webhook_events add column result text;
alter table webhook_events add column attempts int not null default 0;
alter table webhook_events add column reconcile_reason text;
alter table webhook_events add column resolved_at timestamptz;
-- Reserva com prazo: o processador que reservou tem até locked_until para concluir; depois, outro pode retomar.
-- Necessária porque a reserva (claim) e o processamento acontecem em transações diferentes.
alter table webhook_events add column locked_until timestamptz;

alter table webhook_events add constraint webhook_events_attempts_check check (attempts >= 0);
alter table webhook_events add constraint webhook_events_result_check
  check (result is null or result ~ '^(applied|duplicate|ignored_stale|reconcile_[a-z0-9_]+|rejected_[a-z0-9_]+)$');
-- Resultado só existe com processamento concluído
alter table webhook_events add constraint webhook_events_result_processed_check
  check ((result is null) = (processed_at is null) or provider <> 'asaas');
-- Conciliação exige motivo; e só eventos de conciliação podem ser marcados como resolvidos
alter table webhook_events add constraint webhook_events_reconcile_reason_check
  check (result is null or result !~ '^(reconcile|rejected)_' or reconcile_reason is not null);
alter table webhook_events add constraint webhook_events_resolved_check
  check (resolved_at is null or (processed_at is not null and result ~ '^(reconcile|rejected)_'));

-- Pendentes por provedor, na ordem de chegada (só as linhas não processadas entram no índice)
create index webhook_events_pending_idx on webhook_events (provider, created_at, id) where processed_at is null;
-- Conciliações em aberto
create index webhook_events_reconcile_idx on webhook_events (created_at)
  where resolved_at is null and result ~ '^(reconcile|rejected)_';

-- ============================================================
-- Funções da fila (só service role)
-- ============================================================
create function billing_event_max_attempts() returns int
  language sql immutable set search_path = public as $$ select 5 $$;

-- Reserva atômica: pega até p_limit eventos pendentes do provedor, sem reserva vigente e abaixo do limite
-- de tentativas; incrementa attempts e define o prazo da reserva. SKIP LOCKED evita que dois processadores
-- simultâneos peguem o mesmo evento; as condições são revalidadas na linha travada.
create function claim_billing_events(p_limit int default 20, p_provider text default 'asaas', p_lease_seconds int default 120)
  returns setof webhook_events
  language plpgsql security definer set search_path = public as $$
begin
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'p_limit deve estar entre 1 e 100' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;

  return query
  with picked as (
    select e.id
      from webhook_events e
     where e.provider = p_provider
       and e.processed_at is null
       and e.attempts < billing_event_max_attempts()
       and (e.locked_until is null or e.locked_until < now())
     order by e.created_at, e.id
     limit p_limit
     for update skip locked
  )
  update webhook_events e
     set attempts = e.attempts + 1,
         locked_until = now() + make_interval(secs => p_lease_seconds)
    from picked
   where e.id = picked.id
     and e.processed_at is null
     and e.attempts < billing_event_max_attempts()
     and (e.locked_until is null or e.locked_until < now())
  returning e.*;
end;
$$;

-- Conclui o processamento com o resultado de apply_payment_event (ou do mapeamento do webhook).
-- Devolve false se o evento já estava concluído (idempotente). Nunca marca como resolvido.
create function finish_billing_event(p_id bigint, p_result text, p_reconcile_reason text default null)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update webhook_events
     set processed_at = now(),
         result = p_result,
         reconcile_reason = case when p_result ~ '^(reconcile|rejected)_' then coalesce(p_reconcile_reason, p_result) end,
         error = null,
         locked_until = null
   where id = p_id and processed_at is null;
  return found;
end;
$$;

-- Registra falha recuperável: o evento continua pendente e é liberado para nova tentativa.
-- p_error deve ser só técnico (sem dados pessoais); é truncado em 500 caracteres.
create function fail_billing_event(p_id bigint, p_error text)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update webhook_events
     set error = left(coalesce(p_error, 'falha sem detalhe'), 500),
         locked_until = null
   where id = p_id and processed_at is null;
  return found;
end;
$$;

-- ============================================================
-- View de tratamento operacional (sem payload e sem dados pessoais)
-- ============================================================
create view billing_events_attention with (security_invoker = true) as
select e.id,
       e.provider,
       e.external_id,
       e.event_type,
       e.payload ->> 'payment_id' as payment_id,
       case
         when e.processed_at is not null then 'reconciliation'
         when e.attempts >= billing_event_max_attempts() then 'exhausted'
         else 'retrying'
       end as attention,
       e.result,
       e.reconcile_reason,
       e.error,
       e.attempts,
       e.created_at,
       e.processed_at
  from webhook_events e
 where e.provider <> 'zapi'
   and (
     (e.processed_at is not null and e.resolved_at is null and e.result ~ '^(reconcile|rejected)_')
     or (e.processed_at is null and e.error is not null)
     or (e.processed_at is null and e.attempts >= billing_event_max_attempts())
   );

-- ============================================================
-- Permissões
-- ============================================================
revoke all on function billing_event_max_attempts() from public, anon, authenticated;
revoke all on function claim_billing_events(int, text, int) from public, anon, authenticated;
revoke all on function finish_billing_event(bigint, text, text) from public, anon, authenticated;
revoke all on function fail_billing_event(bigint, text) from public, anon, authenticated;
grant execute on function billing_event_max_attempts() to service_role;
grant execute on function claim_billing_events(int, text, int) to service_role;
grant execute on function finish_billing_event(bigint, text, text) to service_role;
grant execute on function fail_billing_event(bigint, text) to service_role;

revoke all on billing_events_attention from public, anon, authenticated;
grant select on billing_events_attention to service_role;
