-- Anota.Ai — compra de pacotes (C4e)
--
-- 1. pack_purchases: registro persistente da INTENÇÃO de compra de um pacote adicional. Uma linha por
--    compra; o id da linha (uuid gerado aqui) é o purchase_id do externalReference da cobrança avulsa
--    no provedor: "pack:<business_id>:<purchase_id>" (formato que o webhook/C3 já reconhece). Nunca
--    apagada; ids do provedor nunca sobrescritos. O resultado financeiro (pagamento e concessão pack)
--    continua em payments/credit_grants, via apply_payment_event — esta tabela guarda só a criação
--    da cobrança.
-- 2. Anti-duplicidade (o risco central da C4e): o Asaas não é idempotente por externalReference, a
--    busca por ela não tem consistência imediata garantida e uma chamada abortada por timeout pode ser
--    concluída depois pelo provedor. Sem um marcador persistente, uma criação incerta (uncertain) de
--    cobrança avulsa poderia gerar COBRANÇA DUPLICADA. O desenho espelha o da C4a:
--      - no máximo UMA compra pendente por negócio (índice único parcial): cliques repetidos e
--        tentativas concorrentes convergem para a MESMA linha e a MESMA referência;
--      - reserva de execução com token e prazo (purchase_token/purchase_locked_until): um executor
--        por vez procura/cria a cobrança; os vínculos exigem o token vigente (fencing);
--      - marcador de criação (charge_create_started_at) gravado com o token ANTES de chamar o
--        provedor (mark_pack_charge_creation). Enquanto estiver gravado, nenhuma execução cria de
--        novo: só procura pela referência. Recusa COMPROVADA do provedor encerra a compra como
--        'failed' (fail_pack_purchase: limpa o marcador e não deixa resíduo bloqueante — uma compra
--        nova é outra linha, com outra referência); qualquer outro resultado mantém o marcador e a
--        compra fica não confirmada até a busca encontrar a cobrança ou a conciliação manual
--        (clear_pack_charge_creation) liberar a criação.
-- 3. A compra exige o cliente do provedor já vinculado pela C4a (subscriptions.provider_customer_id):
--    pacote é adicional de um plano, e criar o cliente (com dados do pagador) é responsabilidade do
--    checkout. Sem cliente → 'no_customer' (a tela da E9 roda o checkout antes).

-- ============================================================
-- 1. Intenção de compra
-- ============================================================
create table pack_purchases (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  provider text not null,
  plan plan_t not null check (plan in ('essencial', 'profissional')),
  credits int not null check (credits > 0),
  amount_cents int not null check (amount_cents > 0),
  method text not null check (method in ('pix', 'card', 'boleto', 'any')),
  status text not null default 'pending' check (status in ('pending', 'charged', 'failed')),
  provider_customer_id text not null,
  provider_charge_id text,
  charge_create_started_at timestamptz,  -- criação da cobrança iniciada e ainda não confirmada
  purchase_token uuid,                   -- reserva de execução da compra (fencing)
  purchase_locked_until timestamptz,
  last_error text,                       -- motivo técnico da falha (sem dado pessoal)
  created_at timestamptz not null default now(),
  linked_at timestamptz,
  failed_at timestamptz,
  updated_at timestamptz not null default now(),
  unique (provider, provider_charge_id),
  check ((status = 'charged') = (provider_charge_id is not null)),
  check ((status = 'failed') = (failed_at is not null))
);
-- No máximo uma compra pendente por negócio: tentativas repetidas reaproveitam a mesma linha/referência.
create unique index pack_purchases_open_uq on pack_purchases (business_id) where status = 'pending';
create index pack_purchases_business_idx on pack_purchases (business_id, created_at);
-- Candidatas à retomada de incertos: pendentes com marcador e sem cobrança vinculada.
create index pack_purchases_unconfirmed_idx on pack_purchases (charge_create_started_at)
  where status = 'pending' and provider_charge_id is null and charge_create_started_at is not null;

-- Ids do provedor e os dados da intenção só podem ser preenchidos, nunca trocados.
create function pack_purchases_guard() returns trigger
  language plpgsql set search_path = public as $$
begin
  if old.provider_customer_id is not null and new.provider_customer_id is distinct from old.provider_customer_id
     or old.provider_charge_id is not null and new.provider_charge_id is distinct from old.provider_charge_id
     or new.provider is distinct from old.provider or new.business_id is distinct from old.business_id
     or new.plan is distinct from old.plan or new.credits is distinct from old.credits
     or new.amount_cents is distinct from old.amount_cents or new.method is distinct from old.method then
    raise exception 'pack_purchases: vínculo e dados da compra não podem ser alterados' using errcode = '23514';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger pack_purchases_guard before update on pack_purchases
  for each row execute function pack_purchases_guard();

alter table pack_purchases enable row level security;
-- sem policies: acesso só pelo service role
revoke all on pack_purchases from public, anon, authenticated;
grant select, insert, update on pack_purchases to service_role;
revoke all on function pack_purchases_guard() from public, anon, authenticated;

-- ============================================================
-- 2. Início da compra
-- ============================================================
-- Resultado (status):
--   ok                  linha pending devolvida (nova ou reaproveitada), com a reserva (purchase_token)
--   in_progress         outra execução detém a reserva vigente (tentar depois)
--   plan_mismatch       compra pendente com outro plano ou outra forma de pagamento
--   no_customer         negócio sem cliente vinculado no provedor (checkout da C4a ainda não feito)
--   provider_conflict   cliente vinculado é de outro provedor (migração manual)
--   unknown_business    negócio inexistente ou excluído
-- due_date: hoje (data civil de America/Sao_Paulo) — cobrança avulsa vence na emissão.
create function begin_pack_purchase(p_business_id uuid, p_plan plan_t, p_method text, p_provider text default 'asaas', p_lease_seconds int default 120)
  returns table (status text, purchase_id uuid, provider_customer_id text, provider_charge_id text, amount_cents int, credits int, due_date date, purchase_token uuid)
  language plpgsql security definer set search_path = public as $$
declare
  s subscriptions;
  offer record;
  open_row pack_purchases;
  today date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  select * into offer from plan_offer(p_plan);
  if p_plan is null or not found then
    raise exception 'plano fora de venda' using errcode = '22023';
  end if;
  if p_method is null or p_method not in ('pix', 'card', 'boleto', 'any') then
    raise exception 'forma de pagamento inválida' using errcode = '22023';
  end if;
  if coalesce(btrim(p_provider), '') = '' then
    raise exception 'p_provider é obrigatório' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;

  -- Mesmo lock de apply_payment_event e begin_subscription_checkout: serializa por negócio.
  select sub.* into s
    from subscriptions sub join businesses b on b.id = sub.business_id
   where sub.business_id = p_business_id and b.deleted_at is null
     for update of sub;
  if not found then
    return query select 'unknown_business'::text, null::uuid, null::text, null::text, null::int, null::int, null::date, null::uuid;
    return;
  end if;

  -- Pacote exige o cliente do checkout (C4a): sem ele, não há para quem cobrar.
  if s.provider_customer_id is null then
    return query select 'no_customer'::text, null::uuid, null::text, null::text, null::int, null::int, null::date, null::uuid;
    return;
  end if;
  if s.billing_provider <> p_provider then
    return query select 'provider_conflict'::text, null::uuid, null::text, null::text, null::int, null::int, null::date, null::uuid;
    return;
  end if;

  select * into open_row from pack_purchases pp where pp.business_id = p_business_id and pp.status = 'pending' for update;

  if open_row.id is not null and (open_row.plan <> p_plan or open_row.method <> p_method) then
    return query select 'plan_mismatch'::text, open_row.id, null::text, null::text, null::int, null::int, null::date, null::uuid;
    return;
  end if;
  if open_row.id is not null and open_row.purchase_locked_until > now() then
    return query select 'in_progress'::text, open_row.id, null::text, null::text, null::int, null::int, null::date, null::uuid;
    return;
  end if;

  if open_row.id is null then
    insert into pack_purchases (business_id, provider, plan, credits, amount_cents, method, provider_customer_id)
    values (p_business_id, p_provider, p_plan, offer.pack_credits, offer.pack_price_cents, p_method, s.provider_customer_id)
    returning * into open_row;
  end if;
  -- Reserva de execução: token novo a cada tomada (invalida o de qualquer execução anterior).
  update pack_purchases
     set purchase_token = gen_random_uuid(),
         purchase_locked_until = now() + make_interval(secs => p_lease_seconds)
   where id = open_row.id
  returning * into open_row;

  return query select 'ok'::text, open_row.id, open_row.provider_customer_id, open_row.provider_charge_id,
                      open_row.amount_cents, open_row.credits, today, open_row.purchase_token;
end;
$$;

-- ============================================================
-- 3. Reserva para reconciliação (retomada de incertos)
-- ============================================================
-- Toma a reserva de UMA compra pendente conhecida (pelo id), para procurar/vincular a cobrança sem
-- criar outra. Resultado: ok | in_progress (reserva vigente de outra execução) | nothing (compra
-- inexistente ou não pendente; se já estiver 'charged', provider_charge_id vem preenchido).
create function claim_pack_purchase(p_purchase_id uuid, p_lease_seconds int default 120)
  returns table (status text, purchase_token uuid, business_id uuid, plan plan_t, amount_cents int, credits int, provider_customer_id text, provider_charge_id text, charge_create_started_at timestamptz)
  language plpgsql security definer set search_path = public as $$
declare
  r pack_purchases;
begin
  if p_lease_seconds is null or p_lease_seconds < 10 or p_lease_seconds > 3600 then
    raise exception 'p_lease_seconds deve estar entre 10 e 3600' using errcode = '22023';
  end if;
  select * into r from pack_purchases where id = p_purchase_id for update;
  if not found then
    return query select 'nothing'::text, null::uuid, null::uuid, null::plan_t, null::int, null::int, null::text, null::text, null::timestamptz;
    return;
  end if;
  if r.status = 'charged' then
    return query select 'nothing'::text, null::uuid, r.business_id, r.plan, r.amount_cents, r.credits,
                        r.provider_customer_id, r.provider_charge_id, r.charge_create_started_at;
    return;
  end if;
  if r.status <> 'pending' then
    return query select 'nothing'::text, null::uuid, null::uuid, null::plan_t, null::int, null::int, null::text, null::text, null::timestamptz;
    return;
  end if;
  if r.purchase_locked_until > now() then
    return query select 'in_progress'::text, null::uuid, r.business_id, r.plan, r.amount_cents, r.credits,
                        r.provider_customer_id, r.provider_charge_id, r.charge_create_started_at;
    return;
  end if;
  update pack_purchases
     set purchase_token = gen_random_uuid(),
         purchase_locked_until = now() + make_interval(secs => p_lease_seconds)
   where id = r.id
  returning * into r;
  return query select 'ok'::text, r.purchase_token, r.business_id, r.plan, r.amount_cents, r.credits,
                      r.provider_customer_id, r.provider_charge_id, r.charge_create_started_at;
end;
$$;

-- ============================================================
-- 4. Marcador, vínculo, falha e liberação
-- ============================================================
-- Marca a criação da cobrança ANTES da chamada ao provedor (só com o token vigente).
-- Resultado: marked | already_marked (criação anterior sem confirmação: NÃO criar) | already_linked | lost | not_open
create function mark_pack_charge_creation(p_purchase_id uuid, p_token uuid)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r pack_purchases;
begin
  if p_token is null then
    raise exception 'p_token é obrigatório' using errcode = '22023';
  end if;
  select * into r from pack_purchases where id = p_purchase_id for update;
  if not found or r.status = 'failed' then return 'not_open'; end if;
  if r.purchase_token is distinct from p_token then return 'lost'; end if;
  if r.provider_charge_id is not null then return 'already_linked'; end if;
  if r.charge_create_started_at is not null then return 'already_marked'; end if;
  update pack_purchases set charge_create_started_at = now() where id = p_purchase_id;
  return 'marked';
end;
$$;

-- Grava a cobrança criada no provedor. Idempotente para os mesmos valores; valor diferente do já
-- gravado (ou cobrança de outra compra) → 'conflict' (nada alterado).
-- Resultado: linked | conflict | not_open (compra inexistente ou encerrada como failed) | lost
create function link_pack_charge(p_purchase_id uuid, p_token uuid, p_charge_id text, p_customer_id text)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r pack_purchases;
begin
  if p_token is null then
    raise exception 'p_token é obrigatório' using errcode = '22023';
  end if;
  if coalesce(btrim(p_charge_id), '') = '' or coalesce(btrim(p_customer_id), '') = '' then
    raise exception 'ids do provedor inválidos' using errcode = '22023';
  end if;
  select * into r from pack_purchases where id = p_purchase_id for update;
  if not found or r.status = 'failed' then return 'not_open'; end if;
  if r.purchase_token is distinct from p_token then return 'lost'; end if;
  if (r.provider_charge_id is not null and r.provider_charge_id <> p_charge_id)
     or r.provider_customer_id <> p_customer_id then
    return 'conflict';
  end if;
  -- A mesma cobrança não pode ser de outra compra (a unique também barra; aqui vira resultado, não erro).
  if exists (select 1 from pack_purchases o
              where o.provider = r.provider and o.provider_charge_id = p_charge_id and o.id <> p_purchase_id) then
    return 'conflict';
  end if;
  update pack_purchases
     set provider_charge_id = p_charge_id,
         status = 'charged',
         charge_create_started_at = null, -- criação confirmada
         linked_at = coalesce(linked_at, now())
   where id = p_purchase_id;
  return 'linked';
end;
$$;

-- Encerra a compra como 'failed' quando a criação comprovadamente NÃO ocorreu (recusa definitiva do
-- provedor, na própria execução, com o token vigente): limpa o marcador e não deixa resíduo — o índice
-- de pendente é parcial em status, então uma compra nova do mesmo negócio é aceita em seguida.
-- Resultado: failed | lost | not_open
create function fail_pack_purchase(p_purchase_id uuid, p_token uuid, p_error text default null)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r pack_purchases;
begin
  if p_token is null then
    raise exception 'p_token é obrigatório' using errcode = '22023';
  end if;
  select * into r from pack_purchases where id = p_purchase_id for update;
  if not found or r.status <> 'pending' then return 'not_open'; end if;
  if r.purchase_token is distinct from p_token then return 'lost'; end if;
  update pack_purchases
     set status = 'failed',
         failed_at = now(),
         charge_create_started_at = null,
         last_error = left(p_error, 500)
   where id = p_purchase_id;
  return 'failed';
end;
$$;

-- Limpa o marcador quando a criação comprovadamente NÃO ocorreu — conciliação MANUAL (SQL Editor),
-- espelho da limpeza manual da C4a. A ausência de reserva vigente NÃO prova que a chamada antiga
-- terminou (o provedor pode concluir uma requisição abortada; um executor antigo pode estar parado
-- entre a marcação e o envio). Por isso exige, cumulativamente:
--   * p_confirm_absent = true: o operador conferiu no provedor que não existe cobrança com a
--     referência "pack:<business_id>:<purchase_id>";
--   * marcador com pelo menos 1 hora (nenhuma chamada da execução antiga pode ainda estar em curso);
--   * nenhuma reserva vigente.
-- A limpeza também invalida o token da última reserva: um executor antigo não grava mais nada.
-- A compra continua 'pending' sem marcador: a próxima tentativa volta a procurar e, sem achar, pode
-- criar com a MESMA referência.
-- Resultado: cleared | not_marked | locked | too_recent | not_confirmed | not_open
create function clear_pack_charge_creation(p_purchase_id uuid, p_confirm_absent boolean default false)
  returns text
  language plpgsql security definer set search_path = public as $$
declare
  r pack_purchases;
begin
  select * into r from pack_purchases where id = p_purchase_id for update;
  if not found or r.status <> 'pending' then return 'not_open'; end if;
  if r.purchase_locked_until > now() then return 'locked'; end if;
  if r.charge_create_started_at is null then return 'not_marked'; end if;
  if not coalesce(p_confirm_absent, false) then return 'not_confirmed'; end if;
  if r.charge_create_started_at > now() - interval '1 hour' then return 'too_recent'; end if;
  update pack_purchases
     set charge_create_started_at = null,
         purchase_token = null,
         purchase_locked_until = null
   where id = p_purchase_id;
  return 'cleared';
end;
$$;

-- Libera a reserva ao fim da execução (só o dono do token vigente). Sem liberar, ela vence pelo prazo.
create function release_pack_purchase(p_purchase_id uuid, p_token uuid)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  update pack_purchases
     set purchase_token = null, purchase_locked_until = null
   where id = p_purchase_id and purchase_token = p_token;
  return found;
end;
$$;

revoke all on function begin_pack_purchase(uuid, plan_t, text, text, int) from public, anon, authenticated;
revoke all on function claim_pack_purchase(uuid, int) from public, anon, authenticated;
revoke all on function mark_pack_charge_creation(uuid, uuid) from public, anon, authenticated;
revoke all on function link_pack_charge(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function fail_pack_purchase(uuid, uuid, text) from public, anon, authenticated;
revoke all on function clear_pack_charge_creation(uuid, boolean) from public, anon, authenticated;
revoke all on function release_pack_purchase(uuid, uuid) from public, anon, authenticated;
grant execute on function begin_pack_purchase(uuid, plan_t, text, text, int) to service_role;
grant execute on function claim_pack_purchase(uuid, int) to service_role;
grant execute on function mark_pack_charge_creation(uuid, uuid) to service_role;
grant execute on function link_pack_charge(uuid, uuid, text, text) to service_role;
grant execute on function fail_pack_purchase(uuid, uuid, text) to service_role;
grant execute on function clear_pack_charge_creation(uuid, boolean) to service_role;
grant execute on function release_pack_purchase(uuid, uuid) to service_role;
