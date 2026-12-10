-- Agenda o worker de envio a cada minuto no próprio Supabase (pg_cron + pg_net).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente, trocando os valores.
--
-- Por que a cada minuto: o worker envia no máximo 1 mensagem por negócio por execução,
-- o que já garante o intervalo mínimo entre mensagens do mesmo número (RN-11).
-- De 15 em 15 minutos, cada negócio enviaria só 4 mensagens por hora.
--
-- Pré-requisitos (Database → Extensions): pg_cron e pg_net habilitadas.

-- 1. Guarde o CRON_SECRET (o mesmo da variável de ambiente da Vercel) no Vault
select vault.create_secret('<CRON_SECRET>', 'avalia_cron_secret', 'Autoriza o pg_cron a chamar /api/jobs/send');

-- 2. Agende a chamada
select cron.schedule(
  'avalia-send-queue',
  '* * * * *',
  $$
  select net.http_post(
    url := 'https://<SEU-DOMINIO>/api/jobs/send',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets where name = 'avalia_cron_secret')
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 55000
  );
  $$
);

-- Conferir execuções:  select * from cron.job_run_details order by start_time desc limit 20;
-- Remover:             select cron.unschedule('avalia-send-queue');
