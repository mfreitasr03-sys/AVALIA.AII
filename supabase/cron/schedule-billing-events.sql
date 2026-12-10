-- Agenda o job de recuperação da fila de eventos financeiros (C3d) no próprio Supabase (pg_cron + pg_net).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente, trocando o domínio.
-- Reutiliza o segredo 'avalia_cron_secret' já criado no Vault por schedule-send.sql (mesmo CRON_SECRET).
--
-- A cada 5 minutos: com o limite de 5 tentativas, uma falha temporária tem cerca de 25 minutos para
-- se resolver antes de o evento ficar "exhausted" (aí, reabrir com requeue_billing_event — docs/billing.md).

select cron.schedule(
  'avalia-billing-events',
  '*/5 * * * *',
  $$
  select net.http_post(
    url := 'https://<SEU-DOMINIO>/api/jobs/billing-events',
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
-- Remover:             select cron.unschedule('avalia-billing-events');
