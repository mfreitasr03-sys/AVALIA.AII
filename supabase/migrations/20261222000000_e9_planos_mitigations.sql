-- ============================================================
-- E9 — Telas de planos e cobrança: mitigações no servidor
-- ============================================================
-- 1. M-1 da auditoria E8 (médio, pré-produção): reversão durante a efetivação deixava
--    `endDate` estranho no provedor sem compensação. A janela é claim → PUT → finish: o
--    lock FOR UPDATE do claim é liberado quando a função retorna e as chamadas ao provedor
--    rodam no TS fora de qualquer trava; a reversão não consultava a trava e o finish com
--    'lost' não registrava nada — pedido nulo + flag nulo → o claim retorna 'nothing' para
--    sempre e o `endDate` estranho fica no provedor.
--
--    Mitigação em duas partes (a auditoria propôs "e/ou"; as duas foram implementadas):
--    (a) a reversão recusa enquanto a trava de efetivação estiver vigente
--        ('effectuation_in_progress' — o usuário retenta em até 120 s e a reversão sucede).
--        É o mesmo padrão da C4b-1, já verificado: `revert_plan_change` recusa com
--        'in_progress' enquanto `sync_locked_until` vigora, e `finish_plan_change_sync`
--        registra a op antes de devolver 'stale'.
--    (b) o finish com 'lost' por MUDANÇA DE DIREÇÃO (pedido revertido/novo pedido entre
--        claim e finish) registra uma op `effectuate` com outcome 'uncertain' e limpa a
--        trava travada — a corrida fica visível em ops, não só via evento
--        `SUBSCRIPTION_UPDATED` (`reconcile_enddate_mismatch`). O 'lost' por token
--        divergente ou trava vencida continua silencioso, como antes (outra execução é
--        dona da reserva e conclui; registrar ali seria ruído).
--    A checagem de direção passou a vir ANTES da checagem de token/prazo: com a trava
--    vencida (> 120 s) e a reversão feita nesse meio-tempo, o 'lost' por prazo engoliria
--    a mudança de direção sem registro. O caso simétrico (pedido novo durante o cleanup)
--    continua se auto-curando: o pedido novo limpa o flag (E7) e a próxima execução
--    re-efetua do zero — agora com a op 'uncertain' registrando a corrida.
--
-- 2. M1 da auditoria E5.1 (médio, pré-E9): corrida com checkout em voo — pagamento tardio
--    reativa a assinatura enquanto o checkout está em voo; se o cliente abandonar o
--    checkout, a linha `pending` fica para sempre (o saneamento do lifecycle só cobre
--    negócios `expired`/`canceled`) e `request_plan_change → not_linked` até limpeza
--    manual + próximo pagamento. Nova função `abandon_pending_checkout`: o dono descarta
--    o checkout não concluído pela tela `/planos` — encerra a linha `pending` quando não
--    há execução em curso (reserva vencida) nem criação recente no provedor (marcador
--    > 1h, mesmo critério do `clear_checkout_creation` manual). Uma linha `pending` nunca
--    tem `provider_subscription_id` (o link vira a linha para 'active'), então nada fica
--    órfão no provedor. O `pending_plan` deste checkout é limpo junto (destrava o
--    `pending_plan_conflict`), salvo se houver troca de plano aberta — nesse caso o
--    `pending_plan` é dela. O que o descarte NÃO restaura: o vínculo (`not_linked`) —
--    a linha antiga é `ended` e só o próximo pagamento mensal a reativa (guarda E5.1);
--    a tela diz isso explicitamente.
--
-- Redefinições integrais (bases indicadas; nenhuma migration mergeada é tocada):
--   revert_subscription_cancellation (base: 20261220000000, E7)
--   finish_cancel_effectuation       (base: 20261221000000, E8)
-- Nova: abandon_pending_checkout.

-- ============================================================
-- 1. Reversão do cancelamento com guarda da trava de efetivação
-- ============================================================
-- Resultado: ok | not_requested (sem pedido) | already_canceled (a finalização já aconteceu —
-- o caminho é reassinar) | effectuation_in_progress (a efetivação está em curso: a trava de
-- 120 s do claim ainda vigora — retentar em instantes) | unknown_business. Limpa o pedido +
-- cancel_at; MANTÉM cancel_provider_confirmed_at para a E8 saber que o provedor ainda tem
-- endDate a limpar.
create or replace function revert_subscription_cancellation(p_business_id uuid)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
begin
  select * into s from subscriptions where business_id = p_business_id for update;
  if not found then return 'unknown_business'; end if;
  if s.cancel_requested_at is null then return 'not_requested'; end if;
  if s.status = 'canceled' then return 'already_canceled'; end if;
  -- M-1 (E8): efetivação em curso (claim vigente, PUT já pode ter acontecido). Reverter aqui
  -- deixaria o endDate estranho no provedor sem compensação: o finish devolveria 'lost' e o
  -- claim passaria a devolver 'nothing' para sempre. Recusar; a trava vence em até 120 s.
  if s.cancel_effectuate_locked_until > now() then return 'effectuation_in_progress'; end if;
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
-- 2. Finish da efetivação: 'lost' por mudança de direção registra op 'uncertain'
-- ============================================================
-- Resultado: 'recorded' | 'lost' (reserva tomada por outra execução, prazo vencido, ou o estado
-- mudou de direção entre o claim e o finish — pedido novo ou reversão no meio do caminho; o
-- próximo job reavalia do zero). Só o dono da reserva vigente registra. 'done' move o flag
-- (effectuate: grava cancel_provider_confirmed_at; cleanup: limpa); qualquer outro outcome só
-- registra a op — a flag não muda e a nova tentativa vem depois. A trava é sempre liberada.
-- M-1 (E8): o 'lost' por mudança de direção registra uma op `effectuate` com outcome
-- 'uncertain' (a corrida fica visível em ops) e limpa a trava travada; o 'lost' por token
-- divergente ou prazo vencido continua silencioso. O outcome 'refused' existe no CHECK mas
-- não é emitido pela efetivação (ver cabeçalho da E8).
create or replace function finish_cancel_effectuation(p_business_id uuid, p_token text, p_direction text,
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
  -- A direção precisa continuar sendo a da reserva — checada ANTES do token/prazo, para a
  -- corrida ficar registrada mesmo com a trava já vencida (reversão feita após os 120 s).
  -- effectuate com pedido nulo (reversão) ou cleanup com pedido novo / flag limpo: o trabalho
  -- do provedor pode já ter acontecido (ex.: PUT de endDate) sem compensação — registrar como
  -- 'uncertain' e liberar a trava travada; o job reavalia do zero na próxima execução.
  if (p_direction = 'effectuate' and s.cancel_requested_at is null)
     or (p_direction = 'cleanup' and (s.cancel_requested_at is not null or s.cancel_provider_confirmed_at is null)) then
    insert into subscription_cancellation_ops (business_id, provider_subscription_id, kind, cancel_at, outcome, error, detail)
    values (p_business_id, s.provider_subscription_id, 'effectuate', s.cancel_at, 'uncertain',
            'direção mudou entre claim e finish (pedido revertido ou novo pedido)', p_detail);
    update subscriptions set cancel_effectuate_locked_until = null, cancel_effectuate_token = null,
           updated_at = now() where business_id = p_business_id;
    return 'lost';
  end if;
  if s.cancel_effectuate_token is distinct from p_token
     or coalesce(s.cancel_effectuate_locked_until <= now(), true) then
    return 'lost';
  end if;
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
-- 3. Descarte do checkout não concluído (M1, E5.1)
-- ============================================================
-- Encerra a linha `pending` de billing_subscriptions do negócio quando o checkout está
-- comprovadamente abandonado: sem reserva vigente (checkout_locked_until vencido ou nulo) e
-- sem criação no provedor iniciada há menos de 1h (mesmo critério do clear_checkout_creation
-- manual — uma chamada abortada ainda pode concluir). Resultado: 'ok' | 'not_open' (sem linha
-- pending) | 'in_progress' (reserva vigente — o checkout pode concluir) | 'too_recent'
-- (marcador de criação recente — aguardar 1h) | 'unknown_business'.
-- Efeitos: a linha vira 'ended' (o que destrava um futuro `begin` — sem ela, `begin` devolveria
-- 'previous_open' quando a assinatura expirar); o `pending_plan` deste checkout é limpo junto
-- (destrava o `pending_plan_conflict` da troca de plano), salvo se houver troca aberta. NÃO
-- restaura o vínculo da troca de plano (`not_linked` permanece até o próximo pagamento mensal
-- reativar a linha antiga — a tela diz isso).
create function abandon_pending_checkout(p_business_id uuid)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  r billing_subscriptions;
  v_open_change boolean;
begin
  select sub.* into s
    from subscriptions sub join businesses b on b.id = sub.business_id
   where sub.business_id = p_business_id and b.deleted_at is null
     for update of sub;
  if not found then return 'unknown_business'; end if;

  select * into r from billing_subscriptions bs
   where bs.business_id = p_business_id and bs.status = 'pending'
     for update;
  if not found then return 'not_open'; end if;
  -- Execução em curso (reserva vigente): não encerrar — o checkout pode concluir.
  if r.checkout_locked_until > now() then return 'in_progress'; end if;
  -- Criação no provedor iniciada há menos de 1h: uma chamada abortada ainda pode concluir
  -- (o marcador só é limpo pelo vínculo ou por recusa definitiva do provedor).
  if (r.customer_create_started_at is not null and r.customer_create_started_at > now() - interval '1 hour')
     or (r.subscription_create_started_at is not null and r.subscription_create_started_at > now() - interval '1 hour') then
    return 'too_recent';
  end if;

  -- Linha encerrada. Uma linha `pending` nunca tem provider_subscription_id (o link vira a
  -- linha para 'active'), então nada fica órfão no provedor.
  update billing_subscriptions
     set status = 'ended', ended_at = now(),
         checkout_token = null, checkout_locked_until = null,
         customer_create_started_at = null, subscription_create_started_at = null,
         updated_at = now()
   where id = r.id;
  -- O pending_plan era deste checkout (begin o grava): limpá-lo destrava o pedido de troca
  -- de plano — mas só se não houver troca aberta (nesse caso o pending_plan é dela).
  select exists (select 1 from subscription_plan_changes c
                  where c.business_id = p_business_id and c.status in ('requested', 'synced', 'reverting'))
    into v_open_change;
  if not v_open_change and s.pending_plan is not null and s.pending_plan = r.plan then
    update subscriptions set pending_plan = null, updated_at = now() where business_id = p_business_id;
  end if;
  return 'ok';
end;
$$;

revoke all on function abandon_pending_checkout(uuid) from public, anon, authenticated;
grant execute on function abandon_pending_checkout(uuid) to service_role;
