-- Agenda a retenção dos cliques (LGPD: click_events com mais de 90 dias são apagados) no próprio Supabase (pg_cron).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente.
-- Executa direto no banco (sem chamada HTTP), diariamente às 3h17 de Brasília (6h17 UTC).
--
-- Pré-requisito (Database → Extensions): pg_cron habilitada.

select cron.schedule('anota-click-retention', '17 6 * * *', $$ select purge_click_events(); $$);

-- Conferir execuções:  select * from cron.job_run_details where jobid = (select jobid from cron.job where jobname = 'anota-click-retention') order by start_time desc limit 20;
-- Remover:             select cron.unschedule('anota-click-retention');
