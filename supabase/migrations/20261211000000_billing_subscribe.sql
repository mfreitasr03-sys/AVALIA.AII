-- Anota.Ai — início da assinatura (C4a)
--
-- 1. billing_subscriptions: histórico de assinaturas no provedor. Uma linha por tentativa de assinar; o id
--    da linha (uuid gerado aqui) é o externalReference da assinatura no Asaas, constante durante todo o
--    checkout (reconciliação de criação incerta). Nunca apagada; ids do provedor nunca sobrescritos.
--    subscriptions continua apontando só para a assinatura vigente (webhook/processador da C3 inalterados).
-- 2. begin_subscription_checkout: abre (ou reaproveita) a linha pending, grava pending_plan e o provedor, e
--    toma a RESERVA DE EXECUÇÃO do checkout (prazo + token). Execução concorrente recebe 'in_progress' e não
--    chama o provedor: só um executor por vez procura/cria cliente e assinatura (o Asaas não é idempotente
--    por externalReference). Vencido o prazo, outra tentativa assume com token novo e volta a procurar antes
--    de criar (resposta perdida continua recuperável).
-- 3. link_billing_subscription: grava cliente e assinatura do provedor na linha e em subscriptions, ANTES
--    de qualquer evento poder ser processado (evento que chega antes fica pendente: fila C3d). Exige o token
--    da reserva vigente (fencing): executor cuja reserva foi assumida por outro recebe 'lost'.
--    release_subscription_checkout libera a reserva ao fim da execução.
-- 3b. Marcador de criação (mark_checkout_creation): gravado com o token ANTES de cada criação no provedor
--    (cliente ou assinatura) e limpo só pelo vínculo (criação confirmada) ou por recusa definitiva do provedor.
--    Enquanto estiver gravado, nenhuma execução cria de novo: só procura pela referência. O provedor não é
--    idempotente por externalReference, a busca não tem garantia documentada de consistência imediata e uma
--    chamada abortada por timeout pode ser concluída depois; sem prova de que a criação não ocorreu, o checkout
--    fica "não confirmado" (recuperável por nova consulta; ou conciliação manual com clear_checkout_creation).
-- 4. Elegibilidade de crédito por tipo (credit_grant_eligible), usada por reserve_credit e available_credits:
--      trial              → só enquanto o trial vale e nenhuma franquia paga começou (não acumula)
--      plan_cycle         → assinatura active, ou past_due dentro da tolerância
--      adjustment         → regra anterior (trial vigente, active, ou past_due na tolerância)
--      pack               → só a validade do próprio pacote (vale mesmo com a assinatura encerrada)

-- ============================================================
-- 1. Histórico
-- ============================================================
create table billing_subscriptions (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  provider text not null,
  plan plan_t not null check (plan in ('essencial', 'profissional')),
  status text not null default 'pending' check (status in ('pending', 'active', 'ended')),
  provider_customer_id text,
  provider_subscription_id text,
  created_at timestamptz not null default now(),
  linked_at timestamptz,
  ended_at timestamptz,
  checkout_token uuid,                 -- reserva de execução do checkout (fencing)
  checkout_locked_until timestamptz,
  customer_create_started_at timestamptz,      -- criação de cliente iniciada e ainda não confirmada
  subscription_create_started_at timestamptz,  -- criação de assinatura iniciada e ainda não confirmada
  updated_at timestamptz not null default now(),
  unique (provider, provider_subscription_id),
  check ((status = 'pending') = (provider_subscription_id is null)),
  check ((status = 'ended') = (ended_at is not null))
);
-- No máximo uma assinatura em aberto (pending ou active) por negócio.
create unique index billing_subscriptions_open_uq on billing_subscriptions (business_id) where status <> 'ended';
create index billing_subscriptions_business_idx on billing_subscriptions (business_id, created_at);

-- Ids do provedor só podem ser preenchidos, nunca trocados (o histórico identifica eventos atrasados, C4f).
create function billing_subscriptions_guard() returns trigger
  language plpgsql set search_path = public as $$
begin
  if old.provider_customer_id is not null and new.provider_customer_id is distinct from old.provider_customer_id
     or old.provider_subscription_id is not null and new.provider_subscription_id is distinct from old.provider_subscription_id
     or new.provider is distinct from old.provider or new.business_id is distinct from old.business_id
     or new.plan is distinct from old.plan then
    raise exception 'billing_subscriptions: vínculo e plano não podem ser alterados' using errcode = '23514';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger billing_subscriptions_guard before update on billing_subscriptions
  for each row execute function billing_subscriptions_guard();

alter table billing_subscriptions enable row level security;
-- sem policies: acesso só pelo service role
revoke all on billing_subscriptions from public, anon, authenticated;
grant select, insert, update on billing_subscriptions to service_role;
revoke all on function billing_subscriptions_guard() from public, anon, authenticated;

-- ============================================================
-- 2. Início do checkout
-- ============================================================
-- Resultado (status):
--   ok                       linha pending/active devolvida (nova ou reaproveitada), com a reserva (checkout_token)
--   in_progress              outra execução do checkout detém a reserva vigente (tentar depois)
--   already_subscribed       assinatura vigente (active/past_due) — troca de plano é outra etapa (C4c)
--   plan_mismatch            checkout em aberto com outro plano (reaproveitar exige o mesmo plano)
--   previous_open            assinatura anterior ainda em aberto com status encerrado (reassinatura: C4d)
--   provider_conflict        vínculo com outro provedor (migração manual)
--   unknown_business         negócio inexistente ou excluído
-- first_due_date: data civil (America/Sao_Paulo) do fim do trial, ou hoje se o trial já acabou.
create function begin_subscription_checkout(p_business_id uuid, p_plan plan_t, p_provider text default 'asaas', p_lease_seconds int default 120)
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

  update subscriptions
     set pending_plan = p_plan,
         billing_provider = p_provider,
         updated_at = now()
   where business_id = p_business_id;

  return query select 'ok'::text, open_row.id, coalesce(open_row.provider_customer_id, s.provider_customer_id),
                      open_row.provider_subscription_id, due, open_row.checkout_token;
end;
$$;

-- ============================================================
-- 3. Vínculo
-- ============================================================
-- Grava o cliente (e, quando criada, a assinatura) na linha e em subscriptions. Idempotente para os mesmos
-- valores; valor diferente do já gravado → 'conflict' (nada alterado). Não muda status nem plano da
-- assinatura: quem ativa é o pagamento confirmado (apply_payment_event).
-- Resultado: linked | conflict | not_open (linha inexistente ou encerrada) | lost (token não é o da reserva vigente)
create function link_billing_subscription(p_row_id uuid, p_token uuid, p_customer_id text, p_subscription_id text default null)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r billing_subscriptions;
  s subscriptions;
begin
  if p_token is null then
    raise exception 'p_token é obrigatório' using errcode = '22023';
  end if;
  if coalesce(btrim(p_customer_id), '') = '' or (p_subscription_id is not null and btrim(p_subscription_id) = '') then
    raise exception 'ids do provedor inválidos' using errcode = '22023';
  end if;

  select * into r from billing_subscriptions where id = p_row_id;
  if not found or r.status = 'ended' then return 'not_open'; end if;
  select * into s from subscriptions where business_id = r.business_id for update;
  select * into r from billing_subscriptions where id = p_row_id for update;
  if r.status = 'ended' then return 'not_open'; end if;
  if r.checkout_token is distinct from p_token then return 'lost'; end if;

  if (r.provider_customer_id is not null and r.provider_customer_id <> p_customer_id)
     or (s.provider_customer_id is not null and s.provider_customer_id <> p_customer_id)
     or (p_subscription_id is not null and r.provider_subscription_id is not null and r.provider_subscription_id <> p_subscription_id)
     or (s.billing_provider <> r.provider and (s.provider_customer_id is not null or s.provider_subscription_id is not null)) then
    return 'conflict';
  end if;
  -- Outro negócio já usa o mesmo cliente do provedor (unique em subscriptions).
  if exists (select 1 from subscriptions o where o.provider_customer_id = p_customer_id and o.business_id <> r.business_id) then
    return 'conflict';
  end if;

  update billing_subscriptions
     set provider_customer_id = p_customer_id,
         provider_subscription_id = coalesce(p_subscription_id, provider_subscription_id),
         customer_create_started_at = null, -- cliente confirmado
         subscription_create_started_at = case when coalesce(p_subscription_id, provider_subscription_id) is not null
                                               then null else subscription_create_started_at end,
         status = case when coalesce(p_subscription_id, provider_subscription_id) is not null then 'active' else 'pending' end,
         linked_at = case when p_subscription_id is not null and linked_at is null then now() else linked_at end
   where id = p_row_id;

  -- subscriptions aponta para a assinatura vigente (a anterior continua no histórico).
  update subscriptions
     set provider_customer_id = p_customer_id,
         provider_subscription_id = coalesce(p_subscription_id, provider_subscription_id),
         billing_provider = r.provider,
         updated_at = now()
   where business_id = r.business_id;
  return 'linked';
end;
$$;

-- Marca a criação de cliente/assinatura ANTES da chamada ao provedor (só com o token vigente).
-- Resultado: marked | already_marked (criação anterior sem confirmação: NÃO criar) | already_linked | lost | not_open
create function mark_checkout_creation(p_row_id uuid, p_token uuid, p_step text)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r billing_subscriptions;
begin
  if p_token is null or p_step is null or p_step not in ('customer', 'subscription') then
    raise exception 'parâmetros inválidos' using errcode = '22023';
  end if;
  select * into r from billing_subscriptions where id = p_row_id for update;
  if not found or r.status = 'ended' then return 'not_open'; end if;
  if r.checkout_token is distinct from p_token then return 'lost'; end if;
  if p_step = 'customer' then
    if r.provider_customer_id is not null then return 'already_linked'; end if;
    if r.customer_create_started_at is not null then return 'already_marked'; end if;
    update billing_subscriptions set customer_create_started_at = now() where id = p_row_id;
  else
    if r.provider_subscription_id is not null then return 'already_linked'; end if;
    if r.subscription_create_started_at is not null then return 'already_marked'; end if;
    update billing_subscriptions set subscription_create_started_at = now() where id = p_row_id;
  end if;
  return 'marked';
end;
$$;

-- Limpa o marcador quando a criação comprovadamente NÃO ocorreu.
--   Com token (aplicação): recusa definitiva do provedor na própria execução (HTTP 400 com erros de validação,
--   401/403), enquanto a reserva é a vigente.
--   Sem token (conciliação manual, SQL Editor) — a ausência de reserva vigente NÃO prova que a chamada antiga
--   terminou (o provedor pode concluir uma requisição abortada; um executor antigo pode estar parado entre a
--   marcação e o envio). Por isso exige, cumulativamente:
--     * p_confirm_absent = true: o operador conferiu no provedor que não existe cliente/assinatura com a
--       referência (business_id / id da linha) nem cobrança dessa assinatura;
--     * marcador com pelo menos 1 hora (nenhuma chamada da execução antiga pode ainda estar em curso);
--     * nenhuma reserva vigente.
--   A limpeza manual também invalida o token da última reserva: um executor antigo não grava mais nada.
-- Resultado: cleared | not_marked | lost | locked | too_recent | not_confirmed | not_open
create function clear_checkout_creation(p_row_id uuid, p_step text, p_token uuid default null, p_confirm_absent boolean default false)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r billing_subscriptions;
  started timestamptz;
begin
  if p_step is null or p_step not in ('customer', 'subscription') then
    raise exception 'p_step inválido' using errcode = '22023';
  end if;
  select * into r from billing_subscriptions where id = p_row_id for update;
  if not found or r.status = 'ended' then return 'not_open'; end if;
  started := case p_step when 'customer' then r.customer_create_started_at else r.subscription_create_started_at end;
  if p_token is not null then
    if r.checkout_token is distinct from p_token then return 'lost'; end if;
  else
    if r.checkout_locked_until > now() then return 'locked'; end if;
    if started is null then return 'not_marked'; end if;
    if not coalesce(p_confirm_absent, false) then return 'not_confirmed'; end if;
    if started > now() - interval '1 hour' then return 'too_recent'; end if;
  end if;
  if started is null then return 'not_marked'; end if;

  if p_step = 'customer' then
    update billing_subscriptions set customer_create_started_at = null where id = p_row_id;
  else
    update billing_subscriptions set subscription_create_started_at = null where id = p_row_id;
  end if;
  if p_token is null then
    update billing_subscriptions set checkout_token = null, checkout_locked_until = null where id = p_row_id;
  end if;
  return 'cleared';
end;
$$;

-- Libera a reserva ao fim da execução (só o dono do token vigente). Sem liberar, ela vence pelo prazo.
create function release_subscription_checkout(p_row_id uuid, p_token uuid)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update billing_subscriptions
     set checkout_token = null, checkout_locked_until = null
   where id = p_row_id and checkout_token = p_token;
  return found;
end;
$$;

revoke all on function begin_subscription_checkout(uuid, plan_t, text, int) from public, anon, authenticated;
revoke all on function link_billing_subscription(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function release_subscription_checkout(uuid, uuid) from public, anon, authenticated;
revoke all on function mark_checkout_creation(uuid, uuid, text) from public, anon, authenticated;
revoke all on function clear_checkout_creation(uuid, text, uuid, boolean) from public, anon, authenticated;
grant execute on function mark_checkout_creation(uuid, uuid, text) to service_role;
grant execute on function clear_checkout_creation(uuid, text, uuid, boolean) to service_role;
grant execute on function begin_subscription_checkout(uuid, plan_t, text, int) to service_role;
grant execute on function link_billing_subscription(uuid, uuid, text, text) to service_role;
grant execute on function release_subscription_checkout(uuid, uuid) to service_role;

-- ============================================================
-- 4. Elegibilidade por tipo de crédito
-- ============================================================
-- Franquia paga (plan_cycle) depende da assinatura em dia.
create function subscription_plan_eligible(s subscriptions) returns boolean
  language sql stable set search_path = public as $$
  select s.status = 'active'
      or (s.status = 'past_due' and coalesce(s.grace_until > now(), false))
$$;

-- Regra anterior de envio (trial vigente ou assinatura em dia): ajustes manuais e resposta 'ineligible'.
create function subscription_send_eligible(s subscriptions) returns boolean
  language sql stable set search_path = public as $$
  select subscription_plan_eligible(s) or (s.status = 'trialing' and s.trial_ends_at > now())
$$;

create function credit_grant_eligible(g credit_grants, s subscriptions) returns boolean
  language sql stable set search_path = public as $$
  select credit_grant_usable(g)
     and case g.source
           when 'pack' then true -- validade própria (30 dias), independente do status da assinatura
           when 'trial' then s.trial_ends_at > now()
                         and not exists (select 1 from credit_grants p
                                          where p.business_id = g.business_id
                                            and p.source = 'plan_cycle'
                                            and p.valid_from <= now()) -- franquia paga começou: trial não acumula
           when 'plan_cycle' then subscription_plan_eligible(s)
           else subscription_send_eligible(s) -- adjustment
         end
$$;

create or replace function available_credits(p_business_id uuid) returns int
  language sql stable security definer set search_path = public as $$
  select coalesce(sum(g.remaining), 0)::int
    from credit_grants g
    join subscriptions s on s.business_id = g.business_id
   where g.business_id = p_business_id and credit_grant_eligible(g, s)
$$;

create or replace function reserve_credit(p_message_id uuid) returns text
  language plpgsql security definer set search_path = public as $$
declare
  m messages;
  s subscriptions;
  open_total int;
  chosen uuid;
begin
  select * into m from messages where id = p_message_id;
  if not found then raise exception 'mensagem inexistente' using errcode = 'P0002'; end if;
  if m.is_test then return 'test'; end if;

  -- serializa reservas do negócio (cron x "Disparar agora" x eventos de pagamento)
  select * into s from subscriptions where business_id = m.business_id for update;
  if not found then return 'ineligible'; end if;

  select coalesce(-sum(amount), 0) into open_total
    from credit_ledger where message_id = p_message_id and entry_type in ('consume', 'refund');
  if open_total > 0 then return 'already_reserved'; end if;

  -- cota do ciclo/trial antes dos pacotes; dentro de cada grupo, a que vence antes
  select g.id into chosen
    from credit_grants g
   where g.business_id = m.business_id and credit_grant_eligible(g, s)
   order by (g.source in ('trial', 'plan_cycle')) desc, g.expires_at, g.created_at
   limit 1
   for update of g;

  if chosen is null then
    -- Sem crédito elegível: assinatura fora de dia (e trial vencido) → ineligible; senão, sem saldo.
    if not subscription_send_eligible(s) then
      return 'ineligible';
    end if;
    return 'no_credit';
  end if;

  insert into credit_ledger (business_id, grant_id, entry_type, amount, message_id)
  values (m.business_id, chosen, 'consume', -1, p_message_id);
  return 'reserved';
end;
$$;

revoke all on function subscription_plan_eligible(subscriptions) from public, anon, authenticated;
revoke all on function subscription_send_eligible(subscriptions) from public, anon, authenticated;
revoke all on function credit_grant_eligible(credit_grants, subscriptions) from public, anon, authenticated;
grant execute on function subscription_plan_eligible(subscriptions) to service_role;
grant execute on function subscription_send_eligible(subscriptions) to service_role;
grant execute on function credit_grant_eligible(credit_grants, subscriptions) to service_role;
