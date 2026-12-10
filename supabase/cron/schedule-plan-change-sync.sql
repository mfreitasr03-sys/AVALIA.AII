-- Agenda o job de retomada da sincronização de troca de plano (C4b-1) no próprio Supabase (pg_cron + pg_net).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente, trocando o domínio.
-- Reutiliza o segredo 'avalia_cron_secret' já criado no Vault por schedule-send.sql (mesmo CRON_SECRET).
--
-- A cada 5 minutos (mesma cadência da recuperação de eventos financeiros): a pendência de
-- sincronização é quase sempre falha temporária do provedor (timeout/5xx), que costuma se resolver
-- em minutos, e o valor no provedor fica divergente do plano vendido enquanto ela dura — não deve
-- esperar a cadência horária do ciclo de vida (C4d), cujas transições são por prazos de dias/horas.
-- O custo é baixo: seleção leve e no máximo 10 sincronizações por execução, cada uma idempotente
-- (PUT + confirmação por leitura) e protegida pela reserva com token do claim.

select cron.schedule(
  'avalia-plan-change-sync',
  '*/5 * * * *',
  $$
  select net.http_post(
    url := 'https://<SEU-DOMINIO>/api/jobs/plan-change-sync',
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
-- Remover:             select cron.unschedule('avalia-plan-change-sync');
