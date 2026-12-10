-- Anota.Ai — efetivação do cancelamento no provedor (C4b-3) + eventos SUBSCRIPTION_* (etapa E8)
--
-- Escopo desta etapa: a C4b-3 (o que a C4b-2 deixou sem chamadores) e o tratamento dos eventos
-- de assinatura da vigente. Nada aqui muda o pedido/reversão local (E7) nem a finalização do
-- lifecycle — a efetivação só grava `cancel_provider_confirmed_at`, que o lifecycle já consome.
--
-- Desenho (portão §7.2 da homologação E6 LIBERADO em 2026-12-10; estratégia A):
--   Efetivação (job /api/jobs/cancel-effectuate, a cada 5 min, mesmo padrão da E3):
--     pedido pendente (cancel_requested_at, sem confirmação) → PUT endDate = cancel_at − 1 dia
--     + remoção das cobranças futuras (vencimento >= cancel_at, pendentes/vencidas; pagas o
--     provedor recusa com 400 — H6 — e não são removidas) + confirmação por leitura (o fim
--     precisa ser < cancel_at). Só então `cancel_provider_confirmed_at` é gravado e o lifecycle
--     pode finalizar. O PUT é idempotente e a confirmação é por leitura, no padrão da C4b-1:
--     timeout, rede, 5xx ou leitura divergente NUNCA viram sucesso — ficam pendentes para nova
--     tentativa. Recusa 400 vira 'mismatch' (nova tentativa depois): depois dos pré-cheques
--     (assinatura encerrada/removida, fim já correto), um 400 é estado transitório do provedor
--     e a nova tentativa converge pela leitura (ao contrário da C4b-1, aqui não há recusa
--     definitiva que exija recuperação manual — a divergência é sempre resolvível pela leitura).
--     Ciclo pago já encerrado (cancel_at passado) ou assinatura já cancelada localmente
--     (M-1 da auditoria E7: tolerância cancelou com pedido pendente) → DELETE da assinatura
--     (o PUT de um endDate passado não é o caminho; o DELETE remove as pendentes junto — E6
--     T9a/T6b). A reversão do pedido no provedor (limpeza do endDate + restore das cobranças
--     removidas) é o mesmo job, direção 'cleanup', quando o pedido some e o flag fica.
--   Eventos SUBSCRIPTION_* (o provedor emite CREATED/UPDATED/INACTIVATED/DELETED — docs Asaas
--   2026-08-27; NÃO existe SUBSCRIPTION_CANCELED): normalizados, gravados e processados pela
--   mesma fila dos financeiros (C3c/C3d). Decisão em `apply_subscription_event`, que NUNCA
--   escreve estado local: os eventos são observações; o fluxo local (pedido/reversão/
--   efetivação/lifecycle/pagamentos) é a autoridade. Divergência vai para conciliação
--   (reconcile_* na view de atenção). O estado do provedor é lido de volta (GET) para UPDATED
--   e INACTIVATED — D3: o payload é foto da entrega, não da operação.
--
-- Divergências E6 tratadas aqui (entrada completa em hidden_files/etapa-e6-homologacao.md §9.5/§10.4):
--   D1 (listagem exclui removidas): a remoção de futuras usa a listagem (só as vivas interessam)
--       e o registro das removidas vai no detail da op (GET por id e PAYMENT_DELETED continuam
--       sendo as fontes para removida); a listagem nunca é usada como prova de remoção.
--   D2 (nextDueDate já aponta para a próxima cobrança): sem efeito direto (o fim do ciclo não é
--       recalculado aqui); a confirmação usa o endDate lido, não o nextDueDate.
--   D3 (SUBSCRIPTION_UPDATED é foto da entrega): UPDATED/INACTIVATED leem a assinatura de volta
--       (GET) antes de decidir; o payload só identifica a assinatura e o tipo do evento.
--   D4 (id de evento com prefixo por tipo): deduplicação pelo id completo já existe na fila.
--   D6 (C2 gerada em lote, nunca na criação): a remoção de futuras roda DEPOIS do PUT — uma C2
--       gerada pelo lote entre o PUT e a remoção é removida na mesma efetivação; a confirmação
--       por leitura não depende da listagem.
--   H3 (PUT endDate null limpa o fim): a limpeza da reversão usa PUT endDate null e confirma
--       por leitura (fim null); a retomada da geração é consequência do provedor.
--   H6 (remover cobrança paga retorna 400): só pendentes/vencidas são removidas; 400 por
--       cobrança (virou paga entre a listagem e o DELETE) é tolerado e registrado em detail.
--   D8 (simulação ignora deleted): sem efeito aqui (a simulação não é usada pela efetivação).
--   D10 (restore não reativa assinatura): o restore das cobranças na limpeza nunca reativa a
--       assinatura — só devolve as cobranças; a assinatura segue o estado lido no GET.
--   D11 (restore preserva o status): o restore devolve a cobrança no status que tinha; a
--       confirmação da limpeza é só o endDate null, não o status das cobranças.
--   D13 (EXPIRED no lote não significa cobrança pendente removida): a confirmação da efetivação
--       aceita assinatura EXPIRED/INACTIVE como recorrência encerrada — mas as cobranças futuras
--       ainda são removidas (o status não prova que não há pendente).
--   D5/D7/D12: sem efeito direto (D5: Pix só emite PAYMENT_RECEIVED, já tratado; D7: host já é
--       sandbox.asaas.com; D12: canal 1 morto, webhook 2 é a fonte — fora do código).
--
-- Achados do scan de auditoria completa (2026-12-08) e da auditoria E7 tratados aqui:
--   M-1 (auditoria E7 — tolerância cancela com pedido pendente e provedor não confirmado):
--       a efetivação aceita assinatura já 'canceled' localmente com pedido pendente (direção
--       effectuate, caminho DELETE — parar agora) e observa que nesse caminho nenhuma op
--       'finalize' é gravada (só o 'request' existe no histórico).
--   B-2 (auditoria E7 — ramo 'restored' sem guarda de conta excluída): a transição para
--       past_due do ramo 'restored' de apply_payment_event passa a exigir deleted_at nulo; a
--       restauração da cobrança continua (não concede nem reativa). Redefinição integral da
--       função com base na E7 — o diff contra a E7 é SÓ essa guarda (verificado por diff).
--   A-5 (resolveCycle com fallback): sem mudança — os novos caminhos não recalculam ciclo.
--
-- Contrato do provedor (agora COM chamadores): updateSubscription (PUT endDate), deleteCharge,
-- restoreCharge, cancelSubscription (DELETE, só no caminho de parada imediata), getSubscription
-- e listSubscriptionCharges (confirmação e remoção de futuras). `cancelSubscription` (DELETE)
-- continua sem uso no cancelamento a pedido com ciclo vigente — o caminho é o PUT endDate.

-- ============================================================
-- 1. Trava da efetivação (fencing, padrão da C4b-1) + detalhe das ops
-- ============================================================
-- cancel_effectuate_locked_until/token: reserva com token de claim_cancel_effectuation (120 s).
-- Sem eles, duas execuções do job (ou job + chamada manual futura) efetivariam o mesmo pedido
-- ao mesmo tempo — PUT é idempotente, mas a remoção de cobranças e o registro da op não são.
-- detail (jsonb) em subscription_cancellation_ops: o que a efetivação fez, para a limpeza da
-- reversão e para o operador — {direction, provider_end_date, deleted: [{id, due_date}],
-- skipped: [{id, reason}], restored: [...], method}. A op 'effectuate' já existia no CHECK
-- de kind e os outcomes 'done'/'uncertain'/'unavailable'/'mismatch' já existiam no CHECK de
-- outcome (E7) — nenhum CHECK muda.
alter table subscriptions add column cancel_effectuate_locked_until timestamptz;
alter table subscriptions add column cancel_effectuate_token text;
alter table subscription_cancellation_ops add column detail jsonb;

-- ============================================================
-- 2. Reserva da efetivação (claim)
-- ============================================================
-- Resultado: 'ok' (direção + dados + token) | 'nothing' (nada a efetivar) |
-- 'in_progress' (reserva vigente de outra execução).
-- Direções: 'effectuate' (pedido pendente sem confirmação) e 'cleanup' (pedido revertido com
-- flag — o provedor ainda tem o endDate a limpar e as cobranças removidas a restaurar). A
-- limpeza recebe o detail da última op 'effectuate' com outcome 'done' (as cobranças removidas).
-- 'nothing' também quando: já efetivado (pedido + flag — a finalização é do lifecycle), sem
-- vínculo no provedor, ou status fora de active/past_due/canceled (trialing/expired não têm
-- pedido — defensivo). O flag é atualizado na reserva (updated_at): a seleção do job usa
-- updated_at como idade mínima, então uma tentativa falha só é retomada 5 min depois.
create function claim_cancel_effectuation(p_business_id uuid, p_lease_seconds int default 120)
  returns table (status text, direction text, provider_subscription_id text, cancel_at text,
                 subscription_status text, token text, detail jsonb)
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  v_token text;
  v_detail jsonb;
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;
  -- Mesmo lock de apply_payment_event e do pedido/reversão: serializa por negócio.
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then
    return query select 'nothing'::text, null::text, null::text, null::text, null::text, null::text, null::jsonb; return;
  end if;
  if s.cancel_requested_at is null and s.cancel_provider_confirmed_at is null then
    return query select 'nothing'::text, null::text, null::text, null::text, null::text, null::text, null::jsonb; return;
  end if;
  if s.cancel_requested_at is not null and s.cancel_provider_confirmed_at is not null then
    return query select 'nothing'::text, null::text, null::text, null::text, null::text, null::text, null::jsonb; return;
  end if;
  if s.provider_subscription_id is null then
    return query select 'nothing'::text, null::text, null::text, null::text, null::text, null::text, null::jsonb; return;
  end if;
  if s.status not in ('active', 'past_due', 'canceled') then
    return query select 'nothing'::text, null::text, null::text, null::text, null::text, null::text, null::jsonb; return;
  end if;
  if s.cancel_effectuate_locked_until > now() then
    return query select 'in_progress'::text, null::text, null::text, null::text, null::text, null::text, null::jsonb; return;
  end if;
  v_token := gen_random_uuid()::text;
  update subscriptions
     set cancel_effectuate_locked_until = now() + make_interval(secs => p_lease_seconds),
         cancel_effectuate_token = v_token, updated_at = now()
   where business_id = p_business_id;
  if s.cancel_requested_at is not null then
    return query select 'ok'::text, 'effectuate'::text, s.provider_subscription_id, s.cancel_at::text,
                        s.status::text, v_token, null::jsonb;
    return;
  end if;
  -- cleanup: as cobranças removidas pela última efetivação concluída (para restaurar).
  select o.detail into v_detail from subscription_cancellation_ops o
   where o.business_id = p_business_id and o.kind = 'effectuate' and o.outcome = 'done'
   order by o.created_at desc, o.id desc limit 1;
  return query select 'ok'::text, 'cleanup'::text, s.provider_subscription_id, null::text,
                      s.status::text, v_token, v_detail;
end;
$$;

revoke all on function claim_cancel_effectuation(uuid, int) from public, anon, authenticated;
grant execute on function claim_cancel_effectuation(uuid, int) to service_role;

-- ============================================================
-- 3. Conclusão da efetivação (finish)
-- ============================================================
-- Resultado: 'recorded' | 'lost' (reserva tomada por outra execução, prazo vencido, ou o estado
-- mudou de direção entre o claim e o finish — pedido novo ou reversão no meio do caminho; o
-- próximo job reavalia do zero). Só o dono da reserva vigente registra. 'done' move o flag
-- (effectuate: grava cancel_provider_confirmed_at; cleanup: limpa); qualquer outro outcome só
-- registra a op — a flag não muda e a nova tentativa vem depois. A trava é sempre liberada.
-- O outcome 'refused' existe no CHECK mas não é emitido pela efetivação (ver cabeçalho).
create function finish_cancel_effectuation(p_business_id uuid, p_token text, p_direction text,
  p_outcome text, p_error text default null, p_detail jsonb default null)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
begin
  if p_token is null or p_direction not in ('effectuate', 'cleanup') then
    raise exception 'token e direção são obrigatórios' using errcode = '22023';
  end if;
  if p_outcome not in ('done', 'uncertain', 'unavailable', 'mismatch') then
    raise exception 'outcome inválido: %', p_outcome using errcode = '22023';
  end if;
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'lost'; end if;
  if s.cancel_effectuate_token is distinct from p_token
     or coalesce(s.cancel_effectuate_locked_until <= now(), true) then
    return 'lost';
  end if;
  -- O estado precisa continuar sendo o da direção reservada.
  if p_direction = 'effectuate' and s.cancel_requested_at is null then return 'lost'; end if;
  if p_direction = 'cleanup' and s.cancel_requested_at is not null then return 'lost'; end if;
  if p_direction = 'cleanup' and s.cancel_provider_confirmed_at is null then return 'lost'; end if;
  if p_outcome = 'done' then
    if p_direction = 'effectuate' then
      update subscriptions set cancel_provider_confirmed_at = now(), cancel_effectuate_locked_until = null,
             cancel_effectuate_token = null, updated_at = now() where business_id = p_business_id;
    else
      update subscriptions set cancel_provider_confirmed_at = null, cancel_effectuate_locked_until = null,
             cancel_effectuate_token = null, updated_at = now() where business_id = p_business_id;
    end if;
  else
    update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null,
           updated_at = now() where business_id = p_business_id;
  end if;
  insert into subscription_cancellation_ops (business_id, provider_subscription_id, kind, cancel_at, outcome, error, detail)
  values (p_business_id, s.provider_subscription_id, 'effectuate', s.cancel_at, p_outcome,
          case when p_error is null then null else left(p_error, 500) end, p_detail);
  return 'recorded';
end;
$$;

revoke all on function finish_cancel_effectuation(uuid, text, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function finish_cancel_effectuation(uuid, text, text, text, text, jsonb) to service_role;

-- ============================================================
-- 4. Decisão dos eventos SUBSCRIPTION_* (só leitura do estado local)
-- ============================================================
-- apply_subscription_event NÃO escreve estado local: os eventos são observações; o fluxo local
-- (pedido/reversão/efetivação/lifecycle/pagamentos) é a autoridade. Divergência vira
-- reconcile_* (view de atenção); desconhecido vira rejected_*.
--   p_provider_status / p_provider_end_date são o estado LIDO DE VOLTA no provedor pelo TS
--   (GET) para 'updated'/'inactivated' (D3) — null em 'created'/'deleted' (sem leitura).
--   'deleted' como status vivo significa: o GET não achou a assinatura (404) ou ela veio
--   deleted=true.
-- Regras (p_event):
--   created: a assinatura do evento é a vigente → 'applied' (confirmação do vínculo, sem
--     efeito). Sem vínculo vigente nem histórico, o TS já rejeita (unlinked) antes de chamar.
--   updated: com a assinatura ativa, o fim precisa ser o esperado — salvo quando a efetivação
--     ou a limpeza ainda está pendente (o job é a autoridade do endDate e corrige qualquer
--     divergência). Inativa/expirada/removida no provedor: 'applied' se o fim local já era
--     esperado (pedido + flag, ou local já terminal); senão reconcile_provider_inactive /
--     reconcile_provider_deleted (o provedor encerrou por conta própria — atenção humana; o
--     job confirma o fim pela leitura e a finalização segue o flag, nunca o evento).
--   inactivated: 'ignored_stale' se a leitura mostra a assinatura ativa de novo (o evento foi
--     superado); 'applied' se o local já é terminal ou o fim já era esperado (pedido + flag);
--     senão reconcile_provider_inactive. Nunca grava o flag — a confirmação é da efetivação.
--   deleted: 'applied' se o local já é terminal ou a assinatura é só histórica (a remoção da
--     anterior é esperada); senão reconcile_provider_deleted.
-- Histórico (C4f): a assinatura do evento não é a vigente, mas consta do histórico do negócio
-- — a vigente nunca é tocada; 'deleted' da anterior é 'applied', o resto é
-- 'reconcile_historical_subscription'.
-- Fim esperado: com pedido pendente, cancel_at − 1 (o endDate da C4b-3); sem pedido, null.
create function apply_subscription_event(
  p_provider text,
  p_event text,
  p_provider_subscription_id text,
  p_business_id uuid,
  p_provider_status text,
  p_provider_end_date date,
  p_occurred_at timestamptz default null
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  v_historical boolean := false;
  v_expected_end date;
begin
  if p_event is null or p_event not in ('created', 'updated', 'inactivated', 'deleted') then
    raise exception 'evento inválido: %', p_event using errcode = '22023';
  end if;
  if coalesce(btrim(p_provider), '') = '' or coalesce(btrim(p_provider_subscription_id), '') = ''
     or p_business_id is null then
    raise exception 'argumentos obrigatórios ausentes' using errcode = '22023';
  end if;
  if p_event in ('updated', 'inactivated') and p_provider_status is null then
    raise exception 'updated/inactivated exigem o estado lido no provedor' using errcode = '22023';
  end if;

  -- Serializa por negócio: mesmo lock de apply_payment_event e do pedido/reversão.
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'rejected_unknown_business'; end if;
  -- Provedor: assinatura já vinculada a um provedor não aceita evento de outro.
  if s.billing_provider <> p_provider and (s.provider_customer_id is not null or s.provider_subscription_id is not null) then
    return 'rejected_provider';
  end if;

  -- Assinatura anterior (C4f): só o histórico a conhece; a vigente nunca é tocada. (Ao
  -- contrário de apply_payment_event, aqui o vínculo vigente nulo também permite o histórico:
  -- um evento da assinatura anterior pode chegar depois de o vínculo vigente ter sumido.)
  v_historical := exists (select 1 from billing_subscriptions bs
                           where bs.provider = p_provider
                             and bs.provider_subscription_id = p_provider_subscription_id
                             and bs.business_id = p_business_id)
                  and (s.provider_subscription_id is null or s.provider_subscription_id <> p_provider_subscription_id);
  if not v_historical and s.provider_subscription_id is not null and s.provider_subscription_id <> p_provider_subscription_id then
    return 'rejected_subscription';
  end if;
  if not v_historical and s.provider_subscription_id is null then
    return 'rejected_subscription';
  end if;

  if v_historical then
    if p_event = 'deleted' then return 'applied'; end if;
    return 'reconcile_historical_subscription';
  end if;

  -- Fim esperado no provedor: com pedido pendente, cancel_at − 1; sem pedido, nenhum fim.
  v_expected_end := case when s.cancel_requested_at is not null and s.cancel_at is not null
                         then s.cancel_at - 1 else null end;

  if p_event = 'created' then
    return 'applied';
  end if;

  if p_event = 'deleted' then
    if s.status in ('canceled', 'expired') then return 'applied'; end if;
    return 'reconcile_provider_deleted';
  end if;

  if p_event = 'updated' then
    if p_provider_status = 'deleted' then
      if s.status in ('canceled', 'expired') then return 'applied'; end if;
      return 'reconcile_provider_deleted';
    end if;
    if p_provider_status in ('inactive', 'expired') then
      if s.status in ('canceled', 'expired') then return 'applied'; end if;
      if s.cancel_requested_at is not null and s.cancel_provider_confirmed_at is not null then return 'applied'; end if;
      return 'reconcile_provider_inactive';
    end if;
    -- active: o fim precisa ser o esperado — salvo quando a efetivação ou a limpeza ainda
    -- está pendente (o job é a autoridade do endDate e corrige qualquer divergência).
    if s.cancel_requested_at is not null and s.cancel_provider_confirmed_at is null then
      return 'applied';
    end if;
    if s.cancel_requested_at is null and s.cancel_provider_confirmed_at is not null then
      return 'applied';
    end if;
    if p_provider_end_date is distinct from v_expected_end then
      return 'reconcile_enddate_mismatch';
    end if;
    return 'applied';
  end if;

  -- inactivated
  if p_provider_status = 'active' then return 'ignored_stale'; end if;
  if p_provider_status = 'deleted' then
    if s.status in ('canceled', 'expired') then return 'applied'; end if;
    return 'reconcile_provider_deleted';
  end if;
  if s.status in ('canceled', 'expired') then return 'applied'; end if;
  if s.cancel_requested_at is not null and s.cancel_provider_confirmed_at is not null then return 'applied'; end if;
  return 'reconcile_provider_inactive';
end;
$$;

revoke all on function apply_subscription_event(text, text, text, uuid, text, date, timestamptz) from public, anon, authenticated;
grant execute on function apply_subscription_event(text, text, text, uuid, text, date, timestamptz) to service_role;

-- ============================================================
-- 5. apply_payment_event: guarda B-2 no ramo 'restored' (única mudança)
-- ============================================================
-- Redefinição integral com base na migração da E7 (20261220000000 — o diff contra ela é SÓ a
-- guarda abaixo, verificado por diff): a transição para past_due do ramo 'restored' passa a
-- exigir conta não excluída (v_deleted_at nulo). A restauração da cobrança continua; só a
-- escrita de status numa conta excluída é suprimida (B-2 da auditoria E7).
create or replace function apply_payment_event(
  p_provider text,
  p_event text,
  p_provider_payment_id text,
  p_business_id uuid,
  p_kind payment_kind_t,
  p_plan plan_t,
  p_amount_cents int,
  p_credits int default null,
  p_due_date date default null,
  p_next_due_date date default null,
  p_provider_subscription_id text default null,
  p_occurred_at timestamptz default null
) returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  pay payments;
  offer record;
  g credit_grants;
  granted uuid;
  was_paid boolean;
  expected_plan boolean;
  v_historical boolean := false;
  v_deleted_at timestamptz;
  v_existed boolean := false;
  v_start timestamptz;
  v_end timestamptz;
  prev_end timestamptz;
  next_start timestamptz;
  happened_at timestamptz := least(coalesce(p_occurred_at, now()), now());
begin
  if p_event is null or p_event not in ('confirmed', 'overdue', 'refunded', 'canceled', 'restored') then
    raise exception 'evento inválido: %', p_event using errcode = '22023';
  end if;
  if coalesce(btrim(p_provider), '') = '' or coalesce(btrim(p_provider_payment_id), '') = ''
     or p_business_id is null or p_kind is null or p_plan is null or p_amount_cents is null then
    raise exception 'argumentos obrigatórios ausentes' using errcode = '22023';
  end if;

  -- Serializa por negócio: mesmo lock de reserve_credit e de outros eventos do negócio.
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'rejected_unknown_business'; end if;
  -- Provedor: assinatura já vinculada a um provedor não aceita evento de outro.
  if s.billing_provider <> p_provider and (s.provider_customer_id is not null or s.provider_subscription_id is not null) then
    return 'rejected_provider';
  end if;

  -- Validação contra o catálogo (antes de qualquer escrita)
  select * into offer from plan_offer(p_plan);
  if not found then return 'rejected_plan'; end if; -- plano antigo ou desconhecido
  if p_kind = 'subscription' then
    if p_amount_cents <> offer.price_cents then return 'rejected_amount'; end if;
    if p_credits is not null then return 'rejected_credits'; end if;
    if coalesce(btrim(p_provider_subscription_id), '') = '' then
      return 'rejected_subscription';
    end if;

    -- C4f: assinatura do evento não é a vigente, mas consta do histórico deste negócio.
    v_historical := s.provider_subscription_id is not null
                    and s.provider_subscription_id <> p_provider_subscription_id
                    and exists (select 1 from billing_subscriptions bs
                                 where bs.provider = p_provider
                                   and bs.provider_subscription_id = p_provider_subscription_id
                                   and bs.business_id = p_business_id);
    if not v_historical then
      if s.provider_subscription_id is not null and s.provider_subscription_id <> p_provider_subscription_id then
        return 'rejected_subscription';
      end if;

      -- Ciclo pelas datas reais de vencimento
      if p_due_date is null or p_next_due_date is null or p_next_due_date <= p_due_date
         or (extract(year from p_next_due_date) * 12 + extract(month from p_next_due_date))
            - (extract(year from p_due_date) * 12 + extract(month from p_due_date)) <> 1 then
        return 'rejected_period';
      end if;
      v_start := sp_midnight(p_due_date);
      v_end := sp_midnight(p_next_due_date);

      -- Continuidade com os ciclos já registrados do negócio (outros pagamentos de assinatura)
      if exists (select 1 from payments
                  where business_id = p_business_id and kind = 'subscription' and provider_payment_id <> p_provider_payment_id
                    and period_start = v_start and period_end <> v_end) then
        return 'rejected_cycle_overlap'; -- mesmo início, fim diferente
      end if;
      select period_end into prev_end from payments
       where business_id = p_business_id and kind = 'subscription' and provider_payment_id <> p_provider_payment_id
         and period_start < v_start
       order by period_start desc limit 1;
      select period_start into next_start from payments
       where business_id = p_business_id and kind = 'subscription' and provider_payment_id <> p_provider_payment_id
         and period_start > v_start
       order by period_start limit 1;
      if prev_end > v_start or v_end > next_start then
        return 'rejected_cycle_overlap';
      end if;
      if (prev_end < v_start and sp_month_index(prev_end) = sp_month_index(v_start))
         or (v_end < next_start and sp_month_index(v_end) = sp_month_index(next_start)) then
        return 'rejected_cycle_gap'; -- lacuna menor que um passo mensal: datas incoerentes
      end if;
    end if;
  else
    if p_credits is distinct from offer.pack_credits or p_amount_cents <> offer.pack_price_cents then
      return 'rejected_amount';
    end if;
    if p_due_date is not null or p_next_due_date is not null or p_provider_subscription_id is not null then
      return 'rejected_period';
    end if;
  end if;

  -- ---------------------------------------------------------------- C4f: evento tardio
  -- A assinatura do evento é histórica: os efeitos são só sobre o pagamento dela. A vigente
  -- (outra assinatura) não é lida nem escrita além da trava inicial, e nenhuma cota é criada.
  if v_historical then
    select * into pay from payments
     where provider = p_provider and provider_payment_id = p_provider_payment_id for update;
    if not found then
      -- Pagamento desconhecido de assinatura encerrada: nada é registrado nem concedido;
      -- o evento concluído com reconcile_* fica na view de atenção para conciliação humana.
      return 'reconcile_historical_payment';
    end if;
    -- O mesmo pagamento nunca muda de negócio, tipo, plano, valor ou créditos
    if pay.business_id <> p_business_id or pay.kind <> p_kind or pay.plan <> p_plan or pay.amount_cents <> p_amount_cents
       or pay.credits is distinct from p_credits then
      return 'rejected_mismatch';
    end if;

    if p_event = 'confirmed' then
      if pay.status = 'paid' then return 'duplicate'; end if;
      if pay.status in ('refunded', 'canceled') then return 'ignored_stale'; end if;
      -- O fato (dinheiro recebido) é registrado no pagamento existente, sem concessão e sem
      -- tocar a vigente: quem decide o destino (estorno ou ajuste manual) é a conciliação.
      update payments set status = 'paid', paid_at = happened_at, updated_at = now() where id = pay.id;
      return 'reconcile_historical_payment';
    end if;

    if p_event = 'overdue' then
      if pay.status = 'overdue' then return 'duplicate'; end if;
      if pay.status in ('paid', 'refunded', 'canceled') then return 'ignored_stale'; end if;
      update payments set status = 'overdue', updated_at = now() where id = pay.id;
      return 'applied'; -- só o pagamento: a vigente não vira past_due nem cria grace_until
    end if;

    if p_event = 'refunded' then
      if pay.status = 'refunded' then return 'duplicate'; end if;
      was_paid := pay.status = 'paid';
      update payments set status = 'refunded', updated_at = now() where id = pay.id;
      if not was_paid then return 'reconcile_refund_without_confirmation'; end if;
      -- Revoga o saldo restante da concessão do pagamento; o já consumido não volta.
      select * into g from credit_grants where payment_id = pay.id;
      if found and not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type in ('expire', 'revoke')) then
        insert into credit_ledger (business_id, grant_id, entry_type, amount)
        values (p_business_id, g.id, 'revoke', -g.remaining);
      end if;
      return 'applied';
    end if;

    -- E7 (C4b-2; D11): restore de pagamento de assinatura anterior — só o pagamento, sem tocar
    -- a vigente e sem a transição de past_due (o ramo histórico nunca escreve em subscriptions).
    -- Vencida volta vencida, vigente volta pendente; pago/estornado é fato final.
    if p_event = 'restored' then
      if pay.status in ('pending', 'overdue') then return 'duplicate'; end if;
      if pay.status in ('paid', 'refunded', 'failed') then return 'ignored_stale'; end if;
      -- (o CASE precisa do cast: payments.status é o enum payment_status_t, não text).
      update payments set status = (case when p_due_date is not null
                                         and p_due_date < (now() at time zone 'America/Sao_Paulo')::date
                                        then 'overdue' else 'pending' end)::payment_status_t,
             updated_at = now() where id = pay.id;
      return 'applied';
    end if;

    -- canceled
    if pay.status = 'canceled' then return 'duplicate'; end if;
    if pay.status = 'refunded' then return 'ignored_stale'; end if;
    if pay.status = 'paid' then return 'reconcile_paid_payment_canceled'; end if;
    update payments set status = 'canceled', updated_at = now() where id = pay.id;
    return 'applied';
  end if;

  -- Registro do pagamento (único por provedor + id) e trava da linha.
  -- v_existed distingue, no ramo 'restored', "já pendente" (duplicate) de "criado agora" (applied):
  -- o PAYMENT_DELETED pode ter se perdido (D12), então o restore é o primeiro evento do pagamento.
  v_existed := exists (select 1 from payments where provider = p_provider and provider_payment_id = p_provider_payment_id);
  insert into payments (business_id, provider, provider_payment_id, kind, plan, credits, amount_cents, status, period_start, period_end)
  values (p_business_id, p_provider, p_provider_payment_id, p_kind, p_plan, p_credits, p_amount_cents, 'pending', v_start, v_end)
  on conflict (provider, provider_payment_id) do nothing;
  select * into pay from payments where provider = p_provider and provider_payment_id = p_provider_payment_id for update;

  -- O mesmo pagamento nunca muda de negócio, tipo, plano, valor ou ciclo
  if pay.business_id <> p_business_id or pay.kind <> p_kind or pay.plan <> p_plan or pay.amount_cents <> p_amount_cents
     or pay.credits is distinct from p_credits
     or pay.period_start is distinct from v_start or pay.period_end is distinct from v_end then
    return 'rejected_mismatch';
  end if;

  -- Plano esperado: o atual ou o pending_plan registrado antes (pela ação de assinar/trocar de plano, C4)
  -- (IS NOT DISTINCT FROM: plan/pending_plan nulos não podem tornar o resultado nulo)
  expected_plan := p_kind = 'pack' or p_plan is not distinct from s.plan or p_plan is not distinct from s.pending_plan;

  -- ---------------------------------------------------------------- confirmed
  if p_event = 'confirmed' then
    if pay.status = 'paid' then return 'duplicate'; end if;
    if pay.status in ('refunded', 'canceled') then return 'ignored_stale'; end if;
    update payments set status = 'paid', paid_at = happened_at, updated_at = now() where id = pay.id;

    -- E5.1 (M-3 do scan de auditoria completa, 2026-12-08): pagamento de conta excluída não
    -- concede crédito nem reativa a assinatura. O fato (dinheiro recebido) já foi registrado
    -- acima como 'paid'; o que se bloqueia é o benefício. Um único IF cobre pacote, cota de
    -- ciclo e reativação (que vem depois, no mesmo IF de avanço de período). O retorno
    -- reconcile_* flui para a view de atenção via finish_billing_event (genérico para
    -- ^(reconcile|rejected)_), sem tocar o TS — e é o destino certo: dinheiro recebido de conta
    -- excluída é item de conciliação (possível devolução), não aplicação automática. A leitura
    -- de businesses.deleted_at acontece sob a mesma serialização dos eventos do negócio (o lock
    -- FOR UPDATE na linha de subscriptions, tomado no início da função); deleted_at nunca é
    -- limpo por nenhum escritor, então retry nunca mudaria o resultado — concluir, não pendurar.
    -- Estorno (ramo refunded) NÃO passa por aqui e continua aplicado. Limite honesto: a guarda
    -- estanca o dano local (crédito + reativação de conta purgada); não cancela a recorrência no
    -- provedor (isso é a C4b-3) — a exclusão não deve ser vendida como "cancelamento da cobrança".
    select deleted_at into v_deleted_at from businesses where id = p_business_id;
    if v_deleted_at is not null then return 'reconcile_deleted_account'; end if;

    if p_kind = 'pack' then
      insert into credit_grants (business_id, source, plan, payment_id, quantity, valid_from, expires_at)
      values (p_business_id, 'pack', p_plan, pay.id, p_credits, happened_at, happened_at + interval '30 days')
      on conflict (payment_id) where payment_id is not null do nothing;
      return 'applied';
    end if;

    -- Plano inesperado: dinheiro registrado, nenhum crédito, assinatura intacta.
    if not expected_plan then return 'reconcile_unexpected_plan'; end if;

    -- E7 (M-1 do scan de auditoria completa, 2026-12-08): a guarda de 'canceled' ficava DEPOIS
    -- do INSERT da concessão plan_cycle — o evento retornava 'reconcile_canceled_subscription',
    -- mas 1 concessão de 20 créditos já existia para aquele pagamento. A guarda vem agora ANTES
    -- de qualquer concessão: assinatura cancelada nunca ganha cota de ciclo por pagamento tardio
    -- (a reassinatura por begin continua sendo o caminho).
    if s.status = 'canceled' then
      return 'reconcile_canceled_subscription';
    end if;

    -- E7 (C4b-2): pagamento de ciclo iniciado em cancel_at ou depois não concede nem avança o
    -- período — o ciclo pago terminou em cancel_at e o provedor não deve mais cobrar por ele
    -- (a efetivação é a C4b-3). O fato já foi registrado como 'paid'; o retorno reconcile_*
    -- flui para a view de atenção. Vale só para assinatura (o pacote passou pelo ramo acima).
    if s.cancel_at is not null and v_start >= sp_midnight(s.cancel_at) then
      return 'reconcile_payment_after_cancel';
    end if;

    -- Cota do ciclo pago: válida só dentro do próprio ciclo (não acumula, não vale para outro ciclo)
    insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
    values (p_business_id, 'plan_cycle', p_plan, pay.id, plan_credits(p_plan::text), v_start, v_start, v_end)
    on conflict (business_id, period_start) where source = 'plan_cycle' do nothing
    returning id into granted;

    -- Estado da assinatura só avança: pagamento atrasado de ciclo anterior não regride o ciclo vigente.
    if s.current_period_start is null or v_start >= s.current_period_start then
      update subscriptions
         set status = 'active',
             plan = p_plan,
             current_period_start = v_start,
             current_period_end = v_end,
             grace_until = null,
             pending_plan = case when pending_plan = p_plan then null else pending_plan end,
             billing_provider = p_provider,
             provider_subscription_id = p_provider_subscription_id,
             updated_at = now()
       where business_id = p_business_id;
      -- E5.1 (A-1 do scan de auditoria completa, 2026-12-08): a reativação tardia da assinatura
      -- reativa também o vínculo no histórico. O lifecycle (E1) encerra a linha 'active' ao expirar
      -- o trial; sem isso, o pagamento tardio da 1ª cobrança volta a assinatura para 'active' mas
      -- request_plan_change devolve 'not_linked' (exige linha 'active' com o id vigente) e
      -- begin_subscription_checkout devolve 'already_subscribed' — cliente pagante travado para
      -- sempre na troca de plano. A reativação acontece junto com a reativação da assinatura (mesmo
      -- IF) e só para a linha da própria assinatura vigente (o ramo histórico nunca chega aqui:
      -- v_historical é falso quando o id do evento é o vigente). A guarda "sem outra linha aberta"
      -- cobre a corrida em que um novo checkout foi iniciado enquanto 'expired': sem ela, a
      -- reativação violaria billing_subscriptions_open_uq e o evento falharia; com ela, a linha
      -- antiga fica encerrada e o checkout em voo segue (caso raro, sem erro). Não há reativação
      -- quando a assinatura está 'canceled' (o ramo confirmed retorna reconcile_* antes daqui) —
      -- nesse caso a reassinatura por begin continua sendo o caminho, como a E1 provou.
      update billing_subscriptions bs
         set status = 'active', ended_at = null, updated_at = now()
       where bs.business_id = p_business_id
         and bs.provider = p_provider
         and bs.provider_subscription_id = p_provider_subscription_id
         and bs.status = 'ended'
         and not exists (select 1 from billing_subscriptions o
                          where o.business_id = p_business_id and o.status <> 'ended');
    end if;
    if granted is null then return 'reconcile_duplicate_cycle'; end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- overdue
  if p_event = 'overdue' then
    if pay.status = 'overdue' then return 'duplicate'; end if;
    if pay.status in ('paid', 'refunded', 'canceled') then return 'ignored_stale'; end if;
    update payments set status = 'overdue', updated_at = now() where id = pay.id;
    if p_kind = 'subscription' and not expected_plan then return 'reconcile_unexpected_plan'; end if;
    -- E7 (C4b-2): vencimento de ciclo iniciado em cancel_at ou depois é registrado no pagamento,
    -- sem transição para past_due — o período pago já terminou.
    if p_kind = 'subscription' and s.cancel_at is not null and v_start >= sp_midnight(s.cancel_at) then
      return 'reconcile_payment_after_cancel';
    end if;
    -- Inadimplência: só a assinatura ativa, e só por ciclo igual ou posterior ao vigente.
    -- Tolerância de 7 dias a partir do vencimento (data civil em America/Sao_Paulo); não concede cota.
    if p_kind = 'subscription' and s.status in ('active', 'past_due')
       and (s.current_period_start is null or v_start >= s.current_period_start) then
      update subscriptions
         set status = 'past_due',
             grace_until = least(coalesce(grace_until, 'infinity'), sp_midnight(p_due_date + 7)),
             updated_at = now()
       where business_id = p_business_id;
    end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- refunded
  if p_event = 'refunded' then
    if pay.status = 'refunded' then return 'duplicate'; end if;
    was_paid := pay.status = 'paid';
    update payments set status = 'refunded', updated_at = now() where id = pay.id;
    if not was_paid then return 'reconcile_refund_without_confirmation'; end if;
    -- Revoga o saldo restante da concessão do pagamento; o já consumido não volta.
    -- Saldo 0 também revoga (valor 0), encerrando a concessão para estornos de mensagem posteriores.
    select * into g from credit_grants where payment_id = pay.id;
    if found and not exists (select 1 from credit_ledger l where l.grant_id = g.id and l.entry_type in ('expire', 'revoke')) then
      insert into credit_ledger (business_id, grant_id, entry_type, amount)
      values (p_business_id, g.id, 'revoke', -g.remaining);
    end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- restored
  -- E7 (C4b-2; D8/D10/D11 da homologação E6): PAYMENT_RESTORED virou evento financeiro — uma
  -- cobrança removida e restaurada, paga depois, deve conceder (X3c). Antes era só reconcile
  -- (sem efeito) e o pagamento posterior caía em ignored_stale sem franquia. O restore desfaz o
  -- 'deleted' e preserva o status: vencida volta vencida (com a mesma transição de past_due do
  -- ramo overdue — E8/B-2: suprimida para conta excluída), vigente volta pendente. O ramo NÃO
  -- concede nem reativa por si só: pago/
  -- estornado é fato final (ignored_stale); pendente/vencido já está no estado-alvo (duplicate,
  -- exceto o pagamento recém-registrado por este evento, que é 'applied'). Pagamento
  -- desconhecido é registrado como pendente no ciclo (a confirmação posterior passa pelas
  -- guardas normais, inclusive cancel_at e conta excluída). Sem guarda de plano esperado aqui:
  -- o plano é conferido na confirmação; o restore só devolve o estado da cobrança.
  if p_event = 'restored' then
    if pay.status in ('paid', 'refunded', 'failed') then return 'ignored_stale'; end if;
    if pay.status in ('pending', 'overdue') and v_existed then return 'duplicate'; end if;
    -- 'canceled' (ou recém-criado): o restore desfaz o 'deleted' e preserva o status (D11).
    -- (o CASE precisa do cast: payments.status é o enum payment_status_t, não text).
    update payments set status = (case when p_kind = 'subscription' and p_due_date is not null
                                       and p_due_date < (now() at time zone 'America/Sao_Paulo')::date
                                      then 'overdue' else 'pending' end)::payment_status_t,
           updated_at = now() where id = pay.id;
    -- Vencida restaurada: mesma transição de past_due do ramo overdue (com a guarda cancel_at).
    if p_kind = 'subscription' and p_due_date is not null
       and p_due_date < (now() at time zone 'America/Sao_Paulo')::date then
      if s.cancel_at is not null and v_start >= sp_midnight(s.cancel_at) then
        return 'reconcile_payment_after_cancel';
      end if;
      -- E8 (B-2 da auditoria E7): a guarda M-3 (conta excluída) não valia neste ramo — uma
      -- cobrança vencida restaurada de conta excluída transicionava a assinatura para past_due.
      -- A restauração da cobrança continua (não concede nem reativa); só a transição de status
      -- é suprimida para conta excluída. deleted_at nunca é limpo, então o resultado é estável.
      select deleted_at into v_deleted_at from businesses where id = p_business_id;
      if s.status in ('active', 'past_due') and v_deleted_at is null
         and (s.current_period_start is null or v_start >= s.current_period_start) then
        update subscriptions
           set status = 'past_due',
               grace_until = least(coalesce(grace_until, 'infinity'), sp_midnight(p_due_date + 7)),
               updated_at = now()
         where business_id = p_business_id;
      end if;
    end if;
    return 'applied';
  end if;

  -- ---------------------------------------------------------------- canceled
  if pay.status = 'canceled' then return 'duplicate'; end if;
  if pay.status = 'refunded' then return 'ignored_stale'; end if;
  if pay.status = 'paid' then return 'reconcile_paid_payment_canceled'; end if;
  update payments set status = 'canceled', updated_at = now() where id = pay.id;
  return 'applied';
end;
$$;

revoke all on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, date, date, text, timestamptz)
  from public, anon, authenticated;
grant execute on function apply_payment_event(text, text, text, uuid, payment_kind_t, plan_t, int, int, date, date, text, timestamptz)
  to service_role;
