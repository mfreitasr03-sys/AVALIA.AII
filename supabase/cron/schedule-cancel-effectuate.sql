-- Agenda o job de efetivação do cancelamento no provedor (C4b-3, E8) no próprio Supabase (pg_cron + pg_net).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente, trocando o domínio.
-- Reutiliza o segredo 'avalia_cron_secret' já criado no Vault por schedule-send.sql (mesmo CRON_SECRET).
--
-- A cada 5 minutos (mesma cadência da retomada de troca de plano, E3): a pendência de efetivação
-- é quase sempre falha temporária do provedor (timeout/5xx), que costuma se resolver em minutos,
-- e o valor no provedor fica divergente do cancelamento pedido enquanto ela dura — não deve
-- esperar a cadência horária do ciclo de vida (C4d), cujas transições são por prazos de dias/horas.
-- O custo é baixo: seleção leve e no máximo 10 efetivações por execução, cada uma idempotente
-- (PUT + confirmação por leitura) e protegida pela reserva com token do claim.

select cron.schedule(
  'avalia-cancel-effectuate',
  '*/5 * * * *',
  $$
  select net.http_post(
    url := 'https://<SEU-DOMINIO>/api/jobs/cancel-effectuate',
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
-- Remover:             select cron.unschedule('avalia-cancel-effectuate');
