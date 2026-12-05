-- Anota.Ai — token de reserva (fencing) na fila de eventos financeiros (C3a, correção)
--
-- Cenário corrigido: A reserva um evento; a reserva expira durante o processamento; B reserva o mesmo
-- evento; A termina depois. Antes, finish/fail só checavam id e processed_at, e A podia concluir com o
-- seu resultado ou liberar a reserva vigente de B.
--
-- Agora cada reserva gera um lock_token novo (uuid). finish_billing_event e fail_billing_event exigem o
-- token da reserva vigente: um processador com reserva tomada por outro recebe false e não altera nada.
-- Reserva expirada e ainda não retomada continua podendo ser concluída pelo próprio dono (o token ainda é
-- o vigente). Concluir ou falhar limpa o token, o que mantém a conclusão idempotente.

alter table webhook_events add column lock_token uuid;

create or replace function claim_billing_events(p_limit int default 20, p_provider text default 'asaas', p_lease_seconds int default 120)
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
         locked_until = now() + make_interval(secs => p_lease_seconds),
         lock_token = gen_random_uuid() -- nova geração: invalida o token de qualquer reserva anterior
    from picked
   where e.id = picked.id
     and e.processed_at is null
     and e.attempts < billing_event_max_attempts()
     and (e.locked_until is null or e.locked_until < now())
  returning e.*;
end;
$$;

drop function finish_billing_event(bigint, text, text);
drop function fail_billing_event(bigint, text);

-- Conclui o processamento. Só o dono da reserva vigente (lock_token) conclui; devolve false se o evento
-- já foi concluído ou se a reserva pertence a outro processador. Nunca marca como resolvido.
create function finish_billing_event(p_id bigint, p_lock_token uuid, p_result text, p_reconcile_reason text default null)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  if p_lock_token is null then
    raise exception 'p_lock_token é obrigatório' using errcode = '22023';
  end if;
  update webhook_events
     set processed_at = now(),
         result = p_result,
         reconcile_reason = case when p_result ~ '^(reconcile|rejected)_' then coalesce(p_reconcile_reason, p_result) end,
         error = null,
         locked_until = null,
         lock_token = null
   where id = p_id and processed_at is null and lock_token = p_lock_token;
  return found;
end;
$$;

-- Falha recuperável: só o dono da reserva vigente registra e libera. p_error só técnico, até 500 caracteres.
create function fail_billing_event(p_id bigint, p_lock_token uuid, p_error text)
  returns boolean
  language plpgsql security definer set search_path = public as $$
begin
  if p_lock_token is null then
    raise exception 'p_lock_token é obrigatório' using errcode = '22023';
  end if;
  update webhook_events
     set error = left(coalesce(p_error, 'falha sem detalhe'), 500),
         locked_until = null,
         lock_token = null
   where id = p_id and processed_at is null and lock_token = p_lock_token;
  return found;
end;
$$;

revoke all on function finish_billing_event(bigint, uuid, text, text) from public, anon, authenticated;
revoke all on function fail_billing_event(bigint, uuid, text) from public, anon, authenticated;
grant execute on function finish_billing_event(bigint, uuid, text, text) to service_role;
grant execute on function fail_billing_event(bigint, uuid, text) to service_role;
