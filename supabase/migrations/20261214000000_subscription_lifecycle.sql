-- Anota.Ai — ciclo de vida da assinatura (C4d, etapa E1; correção pós-auditoria)
--
-- 1. available_pack_credits(business_id): saldo utilizável SÓ de pacotes (source = 'pack'), com a mesma
--    elegibilidade do banco (credit_grant_eligible: pacote tem validade própria de 30 dias e vale em
--    qualquer status da assinatura). É o sinal por origem que faltava ao worker/decide (RN-19 × RN-16):
--    available_credits agrega todas as origens e não distingue pacote de ciclo/trial.
-- 2. run_subscription_lifecycle(): varredura idempotente das transições vencidas da RN-16:
--      trialing com trial_ends_at vencido          → expired
--      past_due com grace_until vencido (ou nulo)  → canceled (+ canceled_at)
--    Regra de encerramento de billing_subscriptions (correção A1/M1 da auditoria da E1):
--    ao transicionar para status terminal (expired/canceled), encerra as linhas 'active' E 'pending'
--    do negócio cujo checkout_locked_until esteja nulo/vencido — sem isso,
--    begin_subscription_checkout devolve 'previous_open' para canceled/expired com QUALQUER linha
--    aberta e a reassinatura fica travada (a linha 'pending' preservada NÃO é uma tentativa
--    retomável: sem 'ok' de begin não há token novo e link_billing_subscription exige o token da
--    reserva vigente). Linha com reserva vigente (checkout em voo) NÃO é encerrada nessa varredura.
--    Exceção para 'pending' com marcador de criação (*_create_started_at): só é encerrada quando o
--    marcador tem mais de 1 hora (mesmo critério da limpeza manual da C4a em
--    clear_checkout_creation) — encerrar uma 'pending' com marcador recente inviabilizaria a
--    conciliação (clear_checkout_creation devolve 'not_open' para linha encerrada) justamente na
--    janela em que uma criação no provedor pode ainda estar em curso.
--    Saneamento: a mesma varredura encerra, de forma idempotente, linhas abertas sem reserva
--    vigente (e, para 'pending', sem marcador recente) de negócios que JÁ estão em
--    expired/canceled — nenhuma linha aberta fica travada para sempre após a transição.
--    O encerramento é só local/histórico: a linha encerrada é histórico local, o vínculo vigente
--    em subscriptions NÃO é apagado e cancelar a recorrência no provedor continua sendo a C4b-3.
--    Um pagamento tardio de uma assinatura cuja linha foi encerrada segue o tratamento existente
--    de eventos (e, para assinaturas anteriores, o território da C4f, ainda não implementada).
--    Na mesma varredura, mensagens presas em paused_billing cujo atendimento + espera já passou de
--    72h viram skipped_stale (RN-16/RN-14: na reativação, as antigas são descartadas; o worker já faz
--    isso ao reavaliar, mas a varredura não depende da cadência de 1 por negócio do claim).
--    Mensagens de teste (is_test) e de negócios excluídos (deleted_at) ficam fora da varredura stale.
--    Devolve as contagens de cada transição. Sem GRANT para authenticated/anon: só service_role.
-- 3. Emenda à constraint de vínculo de billing_subscriptions (seção 3 abaixo): a constraint da C4a
--    ((status = 'pending') = (provider_subscription_id is null)) supunha que só linhas 'active'
--    viram 'ended' — uma 'pending' encerrada (sem id, por definição) a viola sempre. A regra A1/M1
--    desta etapa encerra 'pending' também, então a invariante é separada por status: 'pending'
--    sem id, 'active' com id, 'ended' com qualquer um dos dois ('active' encerrada tem id;
--    'pending' encerrada não tem — tentativa encerrada sem assinatura no provedor). Esta migration
--    ainda não foi aplicada em nenhum ambiente, por isso a emenda entra nela mesma.

-- ============================================================
-- 1. Saldo só de pacotes
-- ============================================================
create function available_pack_credits(p_business_id uuid) returns int
  language sql stable security definer set search_path = public as $$
  select coalesce(sum(g.remaining), 0)::int
    from credit_grants g
    join subscriptions s on s.business_id = g.business_id
   where g.business_id = p_business_id and g.source = 'pack' and credit_grant_eligible(g, s)
$$;

revoke all on function available_pack_credits(uuid) from public, anon, authenticated;
grant execute on function available_pack_credits(uuid) to service_role;

-- ============================================================
-- 3. Emenda à constraint de vínculo de billing_subscriptions
-- ============================================================
-- (Bloco aplicado antes da seção 2 no arquivo; a ordem física não importa — a constraint nova
-- vale para qualquer escrita posterior à migration, e a função da seção 2 só roda em execução.)
-- A constraint original da C4a (20261211000000, nome automático billing_subscriptions_check) é
-- (status = 'pending') = (provider_subscription_id is null): ela amarra "ser pending" a "não ter
-- id" nos DOIS sentidos, então uma 'pending' que vira 'ended' (regra A1/M1, seção 2) viola a
-- constraint sempre — foi o que a suíte SQL mostrou ao encerrar a primeira 'pending'.
-- A invariante pretendida sempre foi por status, e é ela que fica:
--   pending → provider_subscription_id is null     (checkout aberto, sem assinatura no provedor)
--   active  → provider_subscription_id is not null (assinatura vinculada)
--   ended   → qualquer um dos dois: 'active' encerrada tem id; 'pending' encerrada não tem
--             (tentativa encerrada sem assinatura no provedor — histórico, nunca apagada).
-- A outra constraint da C4a, (status = 'ended') = (ended_at is not null), não muda.
-- Nenhuma função depende da forma antiga: begin/link/mark/clear/release e a troca de plano
-- testam o status explicitamente (status = 'ended' → not_open; linha aberta = status <> 'ended')
-- e nunca inferem status da ausência do id nesta tabela (conferido na correção desta etapa).
alter table billing_subscriptions drop constraint billing_subscriptions_check;
alter table billing_subscriptions add constraint billing_subscriptions_status_link_check
  check ((status <> 'pending' or provider_subscription_id is null)
     and (status <> 'active' or provider_subscription_id is not null));

-- ============================================================
-- 2. Varredura do ciclo de vida (RN-16)
-- ============================================================
-- Linha encerrável pela varredura: aberta ('active'/'pending'), sem reserva vigente e — só para
-- 'pending' — sem marcador de criação recente (<= 1h), pelo motivo do cabeçalho.
create function run_subscription_lifecycle()
  returns table (trial_expired int, grace_canceled int, billing_rows_ended int, stale_paused int)
  language plpgsql security definer set search_path = public as $$
declare
  v_trial int := 0;
  v_canceled int := 0;
  v_ended int := 0;
  v_stale int := 0;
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

  return query select v_trial, v_canceled, v_ended, v_stale;
end;
$$;

revoke all on function run_subscription_lifecycle() from public, anon, authenticated;
grant execute on function run_subscription_lifecycle() to service_role;
