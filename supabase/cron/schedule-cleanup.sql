-- Agenda as limpezas LGPD no próprio Supabase (pg_cron).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente.
-- Executa direto no banco (sem chamada HTTP), diariamente de madrugada em Brasília (UTC-3).
--
-- Pré-requisito (Database → Extensions): pg_cron habilitada.

-- Retenção dos cliques (LGPD: click_events com mais de 90 dias são apagados), 3h17 de Brasília.
select cron.schedule('avalia-click-retention', '17 6 * * *', $$ select purge_click_events(); $$);

-- Expurgo de mensagens descartadas (skipped_stale com mais de 90 dias), 3h27 de Brasília (E2).
select cron.schedule('avalia-stale-messages-purge', '27 6 * * *', $$ select purge_stale_messages(); $$);

-- Purga de contas excluídas há mais de 30 dias (dados pessoais fora, financeiro e opt-outs
-- preservados; a linha do negócio é anonimizada), 3h37 de Brasília (E2).
select cron.schedule('avalia-account-purge', '37 6 * * *', $$ select purge_deleted_accounts(); $$);

-- Conferir execuções:  select * from cron.job_run_details where jobid in (select jobid from cron.job where jobname like 'avalia-%') order by start_time desc limit 20;
-- Remover:             select cron.unschedule('avalia-click-retention');
--                      select cron.unschedule('avalia-stale-messages-purge');
--                      select cron.unschedule('avalia-account-purge');
