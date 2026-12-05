-- Anota.Ai — regras de validade e encerramento no ledger de créditos (correção do PR A)
--
-- Substitui só credit_ledger_apply. Além do que já validava (negócio, mensagem, limite de estorno):
--   - consumo só dentro da validade (valid_from <= now() < expires_at)
--   - concessão expirada ou revogada fica encerrada: sem novo consumo nem estorno
--   - expiração e revogação lançam exatamente o saldo restante (zeram a concessão)
-- A trava FOR UPDATE na concessão continua serializando os lançamentos de cada concessão.

create or replace function credit_ledger_apply() returns trigger
  language plpgsql security definer set search_path = public as $$
declare
  g credit_grants;
  consumed int;
  refunded int;
  closed boolean;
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

  select exists (
    select 1 from credit_ledger where grant_id = new.grant_id and entry_type in ('expire', 'revoke')
  ) into closed;
  if closed then
    raise exception 'concessão encerrada (expirada ou revogada)' using errcode = '23514';
  end if;

  if new.entry_type = 'consume' and (now() < g.valid_from or now() >= g.expires_at) then
    raise exception 'concessão fora da validade' using errcode = '23514';
  end if;
  if new.entry_type in ('expire', 'revoke') and new.amount <> -g.remaining then
    raise exception 'expiração e revogação devem lançar todo o saldo restante (%)', g.remaining using errcode = '23514';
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
