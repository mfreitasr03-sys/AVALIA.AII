-- Anota.Ai — cancelamento local da assinatura (C4b-2, etapa E7)
--
-- Escopo desta etapa: SÓ o lado local. O pedido de cancelamento, a reversão local, a
-- finalização pelo ciclo de vida e as guardas que impedem efeitos depois do cancelamento.
-- A efetivação no provedor (PUT de endDate, remoção de cobranças futuras, limpeza do endDate
-- na reversão) é a C4b-3 (E8) — nenhuma chamada ao Asaas é feita aqui.
--
-- Desenho (portão §7.2 da homologação E6 LIBERADO em 2026-12-10; estratégia A):
--   cancel_at = primeiro dia NÃO coberto pelo ciclo pago = current_period_end (data civil SP).
--   O endDate do provedor (E8) é cancel_at − 1 dia. A assinatura só vira 'canceled' no
--   lifecycle quando: pedido registrado + now() >= cancel_at + efetivação no provedor
--   confirmada (cancel_provider_confirmed_at, gravado pela E8). Sem a confirmação do provedor,
--   NÃO há transição local — o cliente continuaria sendo cobrado no Asaas.
--   Até a finalização, o envio continua (período pago) e decide já barra em 'canceled'.
--
-- Divergências E6 tratadas aqui (entrada completa em hidden_files/etapa-e6-homologacao.md §9.5/§10.4):
--   D1 (listagem exclui removidas): resolveCycle passa a confirmar o fim do ciclo pelo
--       nextDueDate da assinatura (getSubscription) quando a listagem não traz cobrança posterior
--       (A-5 do scan); a listagem nunca é usada como prova de remoção — fontes confiáveis são
--       GET por id e PAYMENT_DELETED. O docstring do contrato (types.ts) e billing.md:76 são
--       corrigidos nesta etapa.
--   D2 (nextDueDate já aponta para a próxima cobrança): é o fallback do resolveCycle; a premissa
--       (remoção não move nextDueDate — E6 T2) é verificada pelas guardas rejected_period /
--       rejected_cycle_overlap do banco, que capturam um fim de ciclo errado (visível, não silencioso).
--   D8 (simulação ignora deleted): PAYMENT_RESTORED vira evento financeiro e apply_payment_event
--       ganha o ramo 'restored' — cobrança removida e restaurada, paga depois, concede (X3c); antes
--       caía em ignored_stale sem franquia. O ramo 'restored' não concede nem reativa por si só.
--   D10 (restore não reativa a assinatura): o ramo 'restored' nunca escreve em subscriptions,
--       exceto a mesma transição de past_due do ramo 'overdue' (que também não reativa).
--   D11 (restore preserva o status): cobrança vencida restaurada volta 'overdue'; vigente, 'pending'.
--   D13 (lote marca EXPIRED com endDate < próximo vencimento): EXPIRED não significa cobrança
--       pendente removida — nenhuma decisão desta etapa presume remoção pelo status da assinatura.
--   D3/D4/D5/D6/D7/D12: sem efeito direto nesta etapa (D3: SUBSCRIPTION_* continua ignorado até a
--       E8; D4: deduplicação pelo id completo já existe na fila; D5: Pix só emite PAYMENT_RECEIVED,
--       já tratado; D6: C2 gerada em lote, nunca na criação — o resolveCycle não presume a C2;
--       D7: host já é sandbox.asaas.com; D12: canal 1 morto, webhook 2 é a fonte — fora do código).
--
-- Achados do scan de auditoria completa (2026-12-08) corrigidos aqui:
--   M-1 (cota concedida antes do guarda de 'canceled'): o guarda de s.status = 'canceled' no ramo
--       'confirmed' de apply_payment_event move para ANTES do INSERT da concessão plan_cycle.
--   M-2 (sync de troca retomada após cancelamento): claim_plan_change_sync recusa ('nothing')
--       quando a assinatura tem cancelamento pedido ou já está 'canceled'; a finalização do
--       cancelamento abandona os pedidos abertos ('abandoned', novo status no CHECK) para não
--       bloquearem nova troca após a reassinatura (o pedido órfão 'synced' + 'duplicate' da E3).
--   A-5 (resolveCycle quebra com cobrança seguinte removida): fallback por nextDueDate (TS).
--
-- Contrato do provedor (sem chamadores nesta etapa — a efetivação é a E8): endDate em
-- UpdateSubscriptionInput + leitura em BillingSubscription; deleteCharge / restoreCharge;
-- paymentDate em BillingCharge.

-- ============================================================
-- 1. Colunas em subscriptions
-- ============================================================
-- cancel_at: primeiro dia não coberto pelo ciclo pago (current_period_end, data civil SP).
-- cancel_provider_confirmed_at: quando a E8 confirmar a efetivação no provedor (PUT de endDate
-- lido de volta); sem ele, o lifecycle NÃO finaliza o cancelamento.
alter table subscriptions add column cancel_at date;
alter table subscriptions add column cancel_provider_confirmed_at timestamptz;

-- ============================================================
-- 2. Histórico de operações de cancelamento (só inclusão)
-- ============================================================
-- kind: request (pedido local), revert (reversão local), effectuate (E8: PUT endDate / DELETE de
-- cobranças / limpeza do endDate), finalize (lifecycle: transição para 'canceled').
-- outcome: 'ok'/'refused' para request/revert/finalize; 'done'/'uncertain'/'unavailable'/
-- 'mismatch'/'refused' para effectuate (mesmo vocabulário de subscription_plan_change_ops).
create table subscription_cancellation_ops (
  id bigint generated always as identity primary key,
  business_id uuid not null references businesses (id) on delete cascade,
  provider_subscription_id text,
  kind text not null check (kind in ('request', 'revert', 'effectuate', 'finalize')),
  cancel_at date,
  outcome text not null check (outcome in ('ok', 'refused', 'done', 'uncertain', 'unavailable', 'mismatch')),
  error text check (char_length(error) <= 500),
  created_at timestamptz not null default now()
);
create index subscription_cancellation_ops_business_idx on subscription_cancellation_ops (business_id, created_at desc);

alter table subscription_cancellation_ops enable row level security;
-- sem policies: acesso só pelo service role
revoke all on subscription_cancellation_ops from public, anon, authenticated;
grant select on subscription_cancellation_ops to service_role;

-- ============================================================
-- 3. Pedidos de troca abandonados pelo cancelamento (novo status terminal)
-- ============================================================
-- 'abandoned' não está no CHECK de aberto de request_plan_change nem no índice único de pedido
-- em aberto, então o pedido encerrado não bloqueia nova troca após a reassinatura. O plano
-- aplicado (se houve) permanece em subscriptions.plan — abandonar não reverte a troca.
alter table subscription_plan_changes drop constraint subscription_plan_changes_status_check;
alter table subscription_plan_changes add constraint subscription_plan_changes_status_check
  check (status in ('requested', 'synced', 'applied', 'reverting', 'reverted', 'abandoned'));

-- ============================================================
-- 4. Pedido de cancelamento
-- ============================================================
-- Resultado: ok (pedido gravado) | duplicate (pedido já existe — mesmo cancel_at) |
-- not_active (trialing/expired/canceled) | not_linked (sem assinatura no provedor) |
-- unknown_business. Grava cancel_requested_at + cancel_at; NÃO toca pedidos de troca de plano
-- (a sincronização fica bloqueada pela guarda do claim; se o cliente reverter o cancelamento,
-- a troca retoma). Não grava op em recusa/duplicata (o retorno é o registro; ops são só para
-- operações executadas, no mesmo padrão de subscription_plan_change_ops).
create function request_subscription_cancellation(p_business_id uuid)
  returns table (status text, cancel_at date)
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  v_cancel_at date;
begin
  -- Mesmo lock de apply_payment_event e begin_subscription_checkout: serializa por negócio.
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then
    return query select 'unknown_business'::text, null::date; return;
  end if;
  if s.cancel_requested_at is not null then
    return query select 'duplicate'::text, s.cancel_at; return;
  end if;
  if s.status not in ('active', 'past_due') then
    return query select 'not_active'::text, null::date; return;
  end if;
  if s.provider_subscription_id is null then
    return query select 'not_linked'::text, null::date; return;
  end if;
  -- cancel_at = primeiro dia não coberto pelo ciclo pago = current_period_end (data civil SP).
  -- Sem ciclo registrado (assinatura ativa sem pagamento confirmado), vigência imediata.
  -- cancel_provider_confirmed_at é limpo: o flag é do pedido ANTERIOR (a reversão o mantém para
  -- a E8 limpar o endDate); um pedido novo começa sem confirmação — sem isso, o lifecycle
  -- poderia finalizar sem a E8 re-confirmar o endDate deste pedido.
  v_cancel_at := coalesce((s.current_period_end at time zone 'America/Sao_Paulo')::date,
                          (now() at time zone 'America/Sao_Paulo')::date);
  update subscriptions
     set cancel_requested_at = now(), cancel_at = v_cancel_at, cancel_provider_confirmed_at = null,
         updated_at = now()
   where business_id = p_business_id;
  insert into subscription_cancellation_ops (business_id, provider_subscription_id, kind, cancel_at, outcome)
  values (p_business_id, s.provider_subscription_id, 'request', v_cancel_at, 'ok');
  return query select 'ok'::text, v_cancel_at;
end;
$$;

revoke all on function request_subscription_cancellation(uuid) from public, anon, authenticated;
grant execute on function request_subscription_cancellation(uuid) to service_role;

-- ============================================================
-- 5. Reversão local do cancelamento
-- ============================================================
-- Resultado: ok | not_requested (sem pedido) | already_canceled (a finalização já aconteceu —
-- o caminho é reassinar) | unknown_business. Limpa o pedido + cancel_at; MANTÉM
-- cancel_provider_confirmed_at para a E8 saber que o provedor ainda tem endDate a limpar.
-- A reversão do pedido no provedor (limpeza do endDate) é a E8; aqui só o lado local.
create function revert_subscription_cancellation(p_business_id uuid)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
begin
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'unknown_business'; end if;
  if s.cancel_requested_at is null then return 'not_requested'; end if;
  if s.status = 'canceled' then return 'already_canceled'; end if;
  update subscriptions
     set cancel_requested_at = null, cancel_at = null, updated_at = now()
   where business_id = p_business_id;
  insert into subscription_cancellation_ops (business_id, provider_subscription_id, kind, cancel_at, outcome)
  values (p_business_id, s.provider_subscription_id, 'revert', s.cancel_at, 'ok');
  return 'ok';
end;
$$;

revoke all on function revert_subscription_cancellation(uuid) from public, anon, authenticated;
grant execute on function revert_subscription_cancellation(uuid) to service_role;

-- ============================================================
-- 6. apply_payment_event: ramo 'restored' + guardas M-1 e cancel_at
-- ============================================================
-- Redefinição integral (base: 20261219000000_reactivate_link_on_late_payment.sql — E5.1).
-- Mudanças desta etapa (marcadas E7):
--   (a) p_event aceita 'restored' (PAYMENT_RESTORED virou evento financeiro — D8/X3c).
--   (b) M-1: guarda de s.status = 'canceled' ANTES do INSERT da concessão plan_cycle.
--   (c) Regra cancel_at: pagamento de assinatura de ciclo iniciado em cancel_at ou depois não
--       concede nem avança o período ('reconcile_payment_after_cancel'); vale para 'confirmed'
--       (só subscription — o pacote passa pelo ramo próprio) e para 'overdue' (registra vencido,
--       sem transição para past_due). 'refunded'/'canceled' não precisam da guarda (só atuam no
--       pagamento; a revogação sem concessão é no-op).
--   (d) Ramo 'restored' (caminho vigente e histórico): cobrança 'canceled' volta a 'pending' ou
--       'overdue' (D11: o restore preserva o status — vencida volta vencida); 'paid'/'refunded'/
--       'failed' → 'ignored_stale'; 'pending'/'overdue' já no estado-alvo → 'duplicate'.
--       Pagamento desconhecido é registrado como pendente no ciclo (a confirmação posterior
--       passa pelas guardas normais, inclusive cancel_at e conta excluída). A vencida restaurada
--       aplica a mesma transição de past_due do ramo 'overdue' (com a guarda cancel_at).
-- Fora desta etapa: o ramo histórico continua sem tocar a vigente; o estorno de conta excluída
-- continua aplicado (M-3); 'canceled' continua sem reativar por pagamento.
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
  -- ramo overdue), vigente volta pendente. O ramo NÃO concede nem reativa por si só: pago/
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
      if s.status in ('active', 'past_due')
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

-- ============================================================
-- 7. claim_plan_change_sync: guarda M-2 (não sincronizar assinatura cancelada)
-- ============================================================
-- Redefinição (base: 20261212000200_plan_change_quarantine.sql — quarentena preservada).
-- Mudanças desta etapa (marcadas E7):
--   (a) Ordem de travas: subscriptions → pedido (a mesma de request/revert/finish/reopen).
--       Antes, o claim travava só o pedido; o finish trava subscriptions primeiro — a ordem
--       invertida podia travar (deadlock) os dois em concorrência.
--   (b) M-2: pedido de assinatura com cancelamento pedido ou já 'canceled' devolve 'nothing'
--       (nada a sincronizar) — o PUT no provedor cobraria o preço novo numa assinatura que vai
--       morrer. O pedido fica para o abandono na finalização do cancelamento
--       (run_subscription_lifecycle) ou para a reversão do cancelamento, quando a sincronização
--       retoma. O job de retomada continua selecionando o pedido (a seleção espelha o claim),
--       mas cada tentativa conclui como 'nothing', sem PUT e sem efeito financeiro.
create or replace function claim_plan_change_sync(p_change_id uuid, p_lease_seconds int default 120)
  returns table (status text, sync_token uuid, provider_subscription_id text, target_cents int, kind text)
  language plpgsql security definer set search_path = public as $$
declare
  c subscription_plan_changes;
  q timestamptz;
  biz uuid;
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;
  -- E7 (a): ordem de travas subscriptions → pedido.
  select business_id into biz from subscription_plan_changes where id = p_change_id;
  if biz is null then
    return query select 'nothing'::text, null::uuid, null::text, null::int, null::text; return;
  end if;
  perform 1 from subscriptions where business_id = biz for update;
  select * into c from subscription_plan_changes where id = p_change_id for update;
  if not found or c.status not in ('requested', 'synced', 'reverting', 'applied') or c.sync_state in ('done', 'failed') then
    return query select 'nothing'::text, null::uuid, null::text, null::int, null::text; return;
  end if;
  -- E7 (b): M-2 — assinatura com cancelamento pedido ou já cancelada não sincroniza.
  -- (colunas qualificadas: o OUT 'status' da função colidiria com a coluna sem alias).
  if exists (select 1 from subscriptions s where s.business_id = biz and (s.cancel_requested_at is not null or s.status = 'canceled')) then
    return query select 'nothing'::text, null::uuid, null::text, null::int, null::text; return;
  end if;
  if c.sync_locked_until > now() then
    return query select 'in_progress'::text, null::uuid, null::text, null::int, null::text; return;
  end if;
  -- Quarentena: pedido aplicado depois de reversão incerta espera 1 hora desde a última dessas operações.
  if c.status = 'applied' then
    q := plan_change_quarantine_until(c.id);
    if q is not null and q > now() then
      return query select 'quarantine'::text, null::uuid, null::text, null::int, null::text; return;
    end if;
  end if;
  update subscription_plan_changes
     set sync_token = gen_random_uuid(), sync_locked_until = now() + make_interval(secs => p_lease_seconds),
         sync_attempts = sync_attempts + 1
   where id = c.id
  returning * into c;
  return query select 'claimed'::text, c.sync_token, c.provider_subscription_id,
                      case when c.status = 'reverting' then c.from_price_cents else c.to_price_cents end,
                      case when c.status = 'reverting' then 'revert' else 'apply' end;
end;
$$;

revoke all on function claim_plan_change_sync(uuid, int) from public, anon, authenticated;
grant execute on function claim_plan_change_sync(uuid, int) to service_role;

-- ============================================================
-- 8. begin_subscription_checkout: limpar os flags de cancelamento na reassinatura
-- ============================================================
-- Redefinição (base: 20261211000000_billing_subscribe.sql). Mudança desta etapa (E7): ao iniciar
-- um novo checkout, os flags do cancelamento anterior são limpos — senão o novo ciclo herdaria
-- o bloqueio de troca de plano (claim recusa com cancel_requested_at setado) e a finalização do
-- lifecycle (que exige cancel_requested_at + cancel_at + provedor confirmado). A limpeza só
-- acontece no caminho 'ok' (após todas as recusas), ou seja, quando um checkout de fato começa.
-- A reversão local do cancelamento (seção 5) e a reassinatura não se sobrepõem: reverter exige
-- assinatura ativa/past_due; reassinar exige canceled/expired — nunca o mesmo ciclo.
create or replace function begin_subscription_checkout(p_business_id uuid, p_plan plan_t, p_provider text default 'asaas', p_lease_seconds int default 120)
  returns table (status text, row_id uuid, provider_customer_id text, provider_subscription_id text, first_due_date date, checkout_token uuid)
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  open_row billing_subscriptions;
  today date := (now() at time zone 'America/Sao_Paulo')::date;
  due date;
begin
  if p_plan is null or p_plan not in ('essencial', 'profissional') then
    raise exception 'plano fora de venda' using errcode = '22023';
  end if;
  if coalesce(btrim(p_provider), '') = '' then
    raise exception 'p_provider é obrigatório' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;

  -- Mesmo lock de apply_payment_event e reserve_credit: serializa por negócio.
  select sub.* into s
    from subscriptions sub join businesses b on b.id = sub.business_id
   where sub.business_id = p_business_id and b.deleted_at is null
     for update of sub;
  if not found then
    return query select 'unknown_business'::text, null::uuid, null::text, null::text, null::date, null::uuid;
    return;
  end if;

  -- Trial antigo com outro provedor padrão (ex.: 'stripe') e sem vínculo: passa a ser Asaas.
  -- Com vínculo de outro provedor: recusa (sem UPDATE em massa, sem sobrescrever).
  if s.billing_provider <> p_provider and (s.provider_customer_id is not null or s.provider_subscription_id is not null) then
    return query select 'provider_conflict'::text, null::uuid, null::text, null::text, null::date, null::uuid;
    return;
  end if;

  select * into open_row from billing_subscriptions bs where bs.business_id = p_business_id and bs.status <> 'ended' for update;

  if s.status in ('active', 'past_due') then
    return query select 'already_subscribed'::text, open_row.id, open_row.provider_customer_id, open_row.provider_subscription_id, null::date, null::uuid;
    return;
  end if;
  if open_row.id is not null and s.status in ('canceled', 'expired') then
    return query select 'previous_open'::text, open_row.id, null::text, null::text, null::date, null::uuid;
    return;
  end if;
  if open_row.id is not null and open_row.plan <> p_plan then
    return query select 'plan_mismatch'::text, open_row.id, null::text, null::text, null::date, null::uuid;
    return;
  end if;
  if open_row.id is not null and open_row.checkout_locked_until > now() then
    return query select 'in_progress'::text, open_row.id, null::text, null::text, null::date, null::uuid;
    return;
  end if;

  due := case when s.status = 'trialing' and s.trial_ends_at > now()
              then greatest((s.trial_ends_at at time zone 'America/Sao_Paulo')::date, today)
              else today end;

  if open_row.id is null then
    insert into billing_subscriptions (business_id, provider, plan, provider_customer_id)
    values (p_business_id, p_provider, p_plan, s.provider_customer_id)
    returning * into open_row;
  end if;
  -- Reserva de execução: token novo a cada tomada (invalida o de qualquer execução anterior).
  update billing_subscriptions
     set checkout_token = gen_random_uuid(),
         checkout_locked_until = now() + make_interval(secs => p_lease_seconds)
   where id = open_row.id
  returning * into open_row;

  -- E7: a reassinatura começa um ciclo novo — os flags do cancelamento anterior são limpos
  -- (pedido, vigência e confirmação do provedor). Sem isso, o novo ciclo herdaria o bloqueio
  -- de troca de plano e a finalização do lifecycle.
  update subscriptions
     set pending_plan = p_plan,
         billing_provider = p_provider,
         cancel_requested_at = null,
         cancel_at = null,
         cancel_provider_confirmed_at = null,
         updated_at = now()
   where business_id = p_business_id;

  return query select 'ok'::text, open_row.id, coalesce(open_row.provider_customer_id, s.provider_customer_id),
                      open_row.provider_subscription_id, due, open_row.checkout_token;
end;
$$;

revoke all on function begin_subscription_checkout(uuid, plan_t, text, int) from public, anon, authenticated;
grant execute on function begin_subscription_checkout(uuid, plan_t, text, int) to service_role;

-- ============================================================
-- 9. run_subscription_lifecycle: finalização do cancelamento a pedido
-- ============================================================
-- Redefinição (base: 20261214000000_subscription_lifecycle.sql — C4d preservada).
-- Mudanças desta etapa (marcadas E7):
--   (a) Nova contagem 'cancel_finalized': cancelamentos a pedido finalizados nesta varredura.
--   (b) Cancelamento a pedido: pedido + provedor confirmado + cancel_at alcançado → 'canceled'
--       (+ canceled_at), encerrando as linhas abertas encerráveis (mesma regra da C4d) e
--       registrando uma op 'finalize' por assinatura. Sem a confirmação do provedor, NÃO
--       transiciona — a C4b-3 retenta; o pedido fica visível em cancel_requested_at +
--       cancel_provider_confirmed_at nulo após cancel_at.
--   (c) Abandono de pedidos de troca órfãos (M-2): pedidos em aberto ('requested'/'synced'/
--       'reverting', ou 'applied' com sync_state 'pending') de negócios 'canceled' viram
--       'abandoned'. O pending_plan NÃO é limpo aqui: a reassinatura (begin) o sobrescreve, e
--       request_plan_change já é inalcançável atrás de 'not_active' enquanto cancelada.
--       A varredura cobre o cancelamento por tolerância também (o órfão M-2 existe ali).
-- O retorno ganha a 5ª coluna (cancel_finalized): CREATE OR REPLACE não pode mudar o tipo
-- de retorno — por isso o DROP antes do CREATE (os grants são reemitidos no fim, como nas
-- demais redefinições desta migration).
drop function if exists run_subscription_lifecycle();
create function run_subscription_lifecycle()
  returns table (trial_expired int, grace_canceled int, billing_rows_ended int, stale_paused int, cancel_finalized int)
  language plpgsql security definer set search_path = public as $$
declare
  v_trial int := 0;
  v_canceled int := 0;
  v_ended int := 0;
  v_stale int := 0;
  v_cancel_finalized int := 0;
  v_n int := 0;
begin
  -- Trial vencido → expired (o status no banco acompanha o que o decide já assumia pelo trial_ends_at),
  -- encerrando as linhas abertas encerráveis do negócio (regra A1/M1 do cabeçalho).
  with moved as (
    update subscriptions
       set status = 'expired', updated_at = now()
     where status = 'trialing' and trial_ends_at <= now()
    returning business_id
  ), ended as (
    update billing_subscriptions bs
       set status = 'ended', ended_at = now(), updated_at = now()
      from moved
     where bs.business_id = moved.business_id
       and bs.status in ('active', 'pending')
       and coalesce(bs.checkout_locked_until <= now(), true)
       and (bs.status = 'active'
            or ((bs.customer_create_started_at is null or bs.customer_create_started_at <= now() - interval '1 hour')
                and (bs.subscription_create_started_at is null or bs.subscription_create_started_at <= now() - interval '1 hour')))
    returning bs.id
  )
  select (select count(*)::int from moved), (select count(*)::int from ended) into v_trial, v_n;
  v_ended := v_ended + v_n;

  -- Tolerância vencida → canceled (RN-16: past_due → canceled). grace_until nulo em past_due é
  -- tratado como tolerância já vencida: sem ela, subscription_plan_eligible já não concede ciclo.
  -- Mesmo encerramento de linhas abertas do ramo do trial.
  with moved as (
    update subscriptions
       set status = 'canceled', canceled_at = coalesce(canceled_at, now()), updated_at = now()
     where status = 'past_due' and coalesce(grace_until <= now(), true)
    returning business_id
  ), ended as (
    update billing_subscriptions bs
       set status = 'ended', ended_at = now(), updated_at = now()
      from moved
     where bs.business_id = moved.business_id
       and bs.status in ('active', 'pending')
       and coalesce(bs.checkout_locked_until <= now(), true)
       and (bs.status = 'active'
            or ((bs.customer_create_started_at is null or bs.customer_create_started_at <= now() - interval '1 hour')
                and (bs.subscription_create_started_at is null or bs.subscription_create_started_at <= now() - interval '1 hour')))
    returning bs.id
  )
  select (select count(*)::int from moved), (select count(*)::int from ended) into v_canceled, v_n;
  v_ended := v_ended + v_n;

  -- E7 (b): cancelamento a pedido → canceled. A ordem importa: um negócio que também satisfaz
  -- a tolerância já foi cancelado pelo ramo anterior (grace) e não é contado duas vezes.
  with moved as (
    update subscriptions
       set status = 'canceled', canceled_at = coalesce(canceled_at, now()), updated_at = now()
     where status in ('active', 'past_due')
       and cancel_requested_at is not null
       and cancel_provider_confirmed_at is not null
       and cancel_at is not null
       and cancel_at <= (now() at time zone 'America/Sao_Paulo')::date
    returning business_id
  ), ended as (
    update billing_subscriptions bs
       set status = 'ended', ended_at = now(), updated_at = now()
      from moved
     where bs.business_id = moved.business_id
       and bs.status in ('active', 'pending')
       and coalesce(bs.checkout_locked_until <= now(), true)
       and (bs.status = 'active'
            or ((bs.customer_create_started_at is null or bs.customer_create_started_at <= now() - interval '1 hour')
                and (bs.subscription_create_started_at is null or bs.subscription_create_started_at <= now() - interval '1 hour')))
    returning bs.id
  ), ops as (
    insert into subscription_cancellation_ops (business_id, provider_subscription_id, kind, cancel_at, outcome)
    select s.business_id, s.provider_subscription_id, 'finalize', s.cancel_at, 'ok'
      from subscriptions s join moved on moved.business_id = s.business_id
    returning id
  )
  select (select count(*)::int from moved), (select count(*)::int from ended) into v_cancel_finalized, v_n;
  v_ended := v_ended + v_n;

  -- E7 (c): abandono de pedidos de troca órfãos de negócios cancelados (M-2). Idempotente: só
  -- afeta pedidos em aberto; o plano aplicado (se houve) permanece em subscriptions.plan.
  update subscription_plan_changes c
     set status = 'abandoned'
    from subscriptions s
   where s.business_id = c.business_id
     and s.status = 'canceled'
     and (c.status in ('requested', 'synced', 'reverting')
          or (c.status = 'applied' and c.sync_state = 'pending'));

  -- Saneamento: negócios JÁ em expired/canceled com linha aberta encerrável têm a linha encerrada
  -- (idempotente; cobre linhas abertas pré-existentes às transições acima e 'pending' cujo
  -- marcador envelheceu ou cuja reserva venceu depois da transição).
  with ended as (
    update billing_subscriptions bs
       set status = 'ended', ended_at = now(), updated_at = now()
      from subscriptions s
     where s.business_id = bs.business_id
       and s.status in ('expired', 'canceled')
       and bs.status in ('active', 'pending')
       and coalesce(bs.checkout_locked_until <= now(), true)
       and (bs.status = 'active'
            or ((bs.customer_create_started_at is null or bs.customer_create_started_at <= now() - interval '1 hour')
                and (bs.subscription_create_started_at is null or bs.subscription_create_started_at <= now() - interval '1 hour')))
    returning bs.id
  )
  select count(*)::int into v_n from ended;
  v_ended := v_ended + v_n;

  -- paused_billing além do prazo (atendimento + espera + 72h) → skipped_stale.
  -- Fora do escopo: mensagens de teste do dono e mensagens de negócios excluídos (B1).
  with moved as (
    update messages m
       set status = 'skipped_stale',
           failed_reason = 'Pedido com mais de 72h de atraso não é enviado.'
      from appointments a, businesses b
     where m.status = 'paused_billing'
       and a.id = m.appointment_id
       and b.id = m.business_id
       and not m.is_test
       and b.deleted_at is null
       and a.served_at + make_interval(mins => b.delay_minutes) < now() - interval '72 hours'
    returning m.id
  )
  select count(*)::int into v_stale from moved;

  return query select v_trial, v_canceled, v_ended, v_stale, v_cancel_finalized;
end;
$$;

revoke all on function run_subscription_lifecycle() from public, anon, authenticated;
grant execute on function run_subscription_lifecycle() to service_role;
