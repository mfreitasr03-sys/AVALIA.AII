-- Anota.Ai — retenção dos cliques (LGPD, spec §4.4 / RN-12): click_events com mais de 90 dias são apagados.
--
-- purge_click_events(): apaga em lotes os cliques com clicked_at anterior a 90 dias; devolve quantos apagou.
-- Prazo fixo (não parametrizável) para não permitir apagar dados recentes por engano. messages.first_clicked_at
-- (métrica agregada, sem IP nem user-agent) é preservado. Agendamento diário: supabase/cron/schedule-cleanup.sql
-- (não é migração; roda no SQL Editor de cada ambiente).

create function purge_click_events(p_batch int default 10000)
  returns bigint
  language plpgsql security definer set search_path = public as $$
declare
  total bigint := 0;
  n int;
  rounds int := 0;
begin
  if p_batch is null or p_batch < 1 or p_batch > 100000 then
    raise exception 'p_batch deve estar entre 1 e 100000' using errcode = '22023';
  end if;
  loop
    delete from click_events
     where id in (select id from click_events where clicked_at < now() - interval '90 days' order by id limit p_batch);
    get diagnostics n = row_count;
    total := total + n;
    rounds := rounds + 1;
    exit when n < p_batch or rounds >= 100; -- teto por execução; o restante sai na próxima
  end loop;
  return total;
end;
$$;

revoke all on function purge_click_events(int) from public, anon, authenticated;
grant execute on function purge_click_events(int) to service_role;
