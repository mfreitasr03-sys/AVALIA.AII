-- Anota.Ai — fundação de créditos e pagamentos (PR A, parte 2)
--
-- Independente de provedor (Stripe, Asaas...). Só estrutura e integridade: o motor de consumo,
-- a concessão automática (trial, ciclo, pacote) e os webhooks de pagamento vêm nos próximos PRs.
--
--   payments       um registro por cobrança do provedor (assinatura ou pacote)
--   credit_grants  cada concessão de créditos (trial, ciclo do plano, pacote, ajuste), com validade
--   credit_ledger  livro só de inclusão: concessão, consumo, estorno, expiração, revogação
--
-- Garantias no banco:
--   - uma concessão por pagamento; uma por ciclo do plano; um trial por negócio
--   - saldo de cada concessão (remaining) nunca negativo nem acima do concedido
--   - remaining só muda por lançamento no ledger (trigger), e o ledger não aceita UPDATE/DELETE
--   - uma mensagem consome cada concessão no máximo uma vez (pode usar várias concessões)
--   - estorno de uma mensagem não passa do que ela consumiu daquela concessão

-- ============================================================
-- Ciclo vigente da assinatura (a cota acompanha o ciclo)
-- ============================================================
alter table subscriptions add column current_period_start timestamptz;
alter table subscriptions add constraint subscriptions_period_check
  check (current_period_start is null or current_period_end is null or current_period_end > current_period_start);

-- ============================================================
-- Tipos
-- ============================================================
create type payment_kind_t as enum ('subscription', 'pack');
create type payment_status_t as enum ('pending', 'paid', 'failed', 'refunded', 'canceled');
create type credit_source_t as enum ('trial', 'plan_cycle', 'pack', 'adjustment');
create type ledger_entry_t as enum ('grant', 'consume', 'refund', 'expire', 'revoke');

-- ============================================================
-- payments
-- ============================================================
create table payments (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  provider text not null,
  provider_payment_id text not null,
  kind payment_kind_t not null,
  plan plan_t not null,                -- plano da assinatura cobrada ou do plano ao qual o pacote pertence
  credits int check (credits > 0),     -- pacote: quantidade comprada
  amount_cents int not null check (amount_cents > 0),
  currency text not null default 'BRL' check (currency = 'BRL'),
  status payment_status_t not null default 'pending',
  period_start timestamptz,            -- assinatura: ciclo pago
  period_end timestamptz,
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (provider, provider_payment_id),
  unique (id, business_id),
  check (kind <> 'pack' or credits is not null),
  check (kind <> 'subscription' or (period_start is not null and period_end > period_start)),
  check (status <> 'paid' or paid_at is not null)
);
create index payments_business_idx on payments (business_id, created_at desc);

-- ============================================================
-- credit_grants
-- ============================================================
create table credit_grants (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references businesses (id) on delete cascade,
  source credit_source_t not null,
  plan plan_t,                         -- plano que originou (null em ajuste manual)
  payment_id uuid,
  quantity int not null check (quantity > 0),
  remaining int not null,
  period_start timestamptz,            -- trial e plan_cycle: ciclo coberto
  valid_from timestamptz not null default now(),
  expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  foreign key (payment_id, business_id) references payments (id, business_id),
  check (remaining between 0 and quantity),
  check (expires_at > valid_from),
  check (source <> 'pack' or payment_id is not null),
  check (source not in ('trial', 'plan_cycle') or period_start is not null)
);
-- Nunca duas concessões para o mesmo pagamento (webhook repetido)
create unique index credit_grants_payment_uq on credit_grants (payment_id) where payment_id is not null;
-- Nunca duas cotas para o mesmo ciclo, nem dois trials
create unique index credit_grants_cycle_uq on credit_grants (business_id, period_start) where source = 'plan_cycle';
create unique index credit_grants_trial_uq on credit_grants (business_id) where source = 'trial';
-- Concessões com saldo, por ordem de vencimento (consumo e expiração)
create index credit_grants_available_idx on credit_grants (business_id, expires_at) where remaining > 0;

-- ============================================================
-- credit_ledger (só inclusão)
-- ============================================================
create table credit_ledger (
  id bigint generated always as identity primary key,
  business_id uuid not null references businesses (id) on delete cascade,
  grant_id uuid not null references credit_grants (id) on delete cascade,
  entry_type ledger_entry_t not null,
  amount int not null,
  -- consumo/estorno: mensagem que usou o crédito. "set null" preserva o lançamento financeiro
  -- quando o titular é excluído (LGPD apaga cliente → mensagens).
  message_id uuid references messages (id) on delete set null,
  created_at timestamptz not null default now(),
  check (
    (entry_type in ('grant', 'refund') and amount > 0) or
    (entry_type in ('consume', 'expire', 'revoke') and amount < 0)
  )
);
create unique index credit_ledger_grant_uq on credit_ledger (grant_id) where entry_type = 'grant';
create unique index credit_ledger_consume_uq on credit_ledger (grant_id, message_id) where entry_type = 'consume';
create unique index credit_ledger_refund_uq on credit_ledger (grant_id, message_id) where entry_type = 'refund';
create unique index credit_ledger_expire_uq on credit_ledger (grant_id) where entry_type = 'expire';
create unique index credit_ledger_revoke_uq on credit_ledger (grant_id) where entry_type = 'revoke';
create index credit_ledger_business_idx on credit_ledger (business_id, created_at desc);
create index credit_ledger_message_idx on credit_ledger (message_id) where message_id is not null;

-- ============================================================
-- Integridade entre concessão e ledger
-- ============================================================
-- Nova concessão: começa com remaining = quantity e gera o lançamento 'grant'.
create function credit_grant_init() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  new.remaining := new.quantity;
  return new;
end;
$$;
create trigger credit_grants_init before insert on credit_grants
  for each row execute function credit_grant_init();

create function credit_grant_open_ledger() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  insert into credit_ledger (business_id, grant_id, entry_type, amount)
  values (new.business_id, new.id, 'grant', new.quantity);
  return null;
end;
$$;
create trigger credit_grants_open_ledger after insert on credit_grants
  for each row execute function credit_grant_open_ledger();

-- Lançamento: valida e aplica no saldo da concessão (o check de remaining impede saldo negativo).
create function credit_ledger_apply() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  g credit_grants;
  consumed int;
  refunded int;
begin
  select * into g from credit_grants where id = new.grant_id for update;
  if g.business_id <> new.business_id then
    raise exception 'lançamento de outro negócio' using errcode = '23514';
  end if;
  if new.entry_type = 'grant' then
    if new.amount <> g.quantity then
      raise exception 'concessão deve lançar a quantidade concedida' using errcode = '23514';
    end if;
    return new; -- remaining já nasce igual a quantity
  end if;
  if new.entry_type in ('consume', 'refund') and new.message_id is null then
    raise exception 'consumo e estorno exigem message_id' using errcode = '23514';
  end if;
  if new.message_id is not null
     and not exists (select 1 from messages where id = new.message_id and business_id = new.business_id) then
    raise exception 'mensagem de outro negócio' using errcode = '23514';
  end if;
  if new.entry_type = 'refund' then
    select coalesce(-sum(amount) filter (where entry_type = 'consume'), 0),
           coalesce(sum(amount) filter (where entry_type = 'refund'), 0)
      into consumed, refunded
      from credit_ledger where grant_id = new.grant_id and message_id = new.message_id;
    if new.amount + refunded > consumed then
      raise exception 'estorno maior que o consumo da mensagem' using errcode = '23514';
    end if;
  end if;
  update credit_grants set remaining = remaining + new.amount where id = new.grant_id;
  return new;
end;
$$;
create trigger credit_ledger_apply before insert on credit_ledger
  for each row execute function credit_ledger_apply();

-- ============================================================
-- RLS
-- ============================================================
alter table payments enable row level security;
create policy payments_read on payments for select using (business_id = my_business_id());
alter table credit_grants enable row level security;
create policy credit_grants_read on credit_grants for select using (business_id = my_business_id());
alter table credit_ledger enable row level security;
create policy credit_ledger_read on credit_ledger for select using (business_id = my_business_id());

-- ============================================================
-- GRANTs (sem grants automáticos: ver 20261205030100_explicit_grants)
-- ============================================================
-- Dono: só leitura (saldo, extrato, histórico de pagamentos)
grant select on payments, credit_grants, credit_ledger to authenticated;
-- Servidor: payments muda de status; concessões e ledger são só inclusão
-- (remaining é mantido pelo trigger, que roda como dono da tabela)
grant select, insert, update on payments to service_role;
grant select, insert on credit_grants, credit_ledger to service_role;
grant usage, select on sequence credit_ledger_id_seq to service_role;
-- subscriptions.current_period_start: coberto pelo grant de tabela do service_role
