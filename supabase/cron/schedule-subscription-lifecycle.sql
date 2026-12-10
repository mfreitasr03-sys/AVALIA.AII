-- Agenda o job do ciclo de vida da assinatura (C4d) no próprio Supabase (pg_cron + pg_net).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente, trocando o domínio.
-- Reutiliza o segredo 'avalia_cron_secret' já criado no Vault por schedule-send.sql (mesmo CRON_SECRET).
--
-- A cada hora: as transições são por prazo (fim do trial, fim da tolerância de 7 dias, 72h de
-- paused_billing), então a cadência horária mantém o atraso máximo em ~1h sem custo relevante.

select cron.schedule(
  'avalia-subscription-lifecycle',
  '7 * * * *',
  $$
  select net.http_post(
    url := 'https://<SEU-DOMINIO>/api/jobs/subscription-lifecycle',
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
-- Remover:             select cron.unschedule('avalia-subscription-lifecycle');
