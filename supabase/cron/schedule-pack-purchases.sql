-- Agenda o job de retomada das compras de pacote com criação incerta (C4e) no próprio Supabase (pg_cron + pg_net).
-- NÃO é uma migração: rode uma vez no SQL Editor de cada ambiente, trocando o domínio.
-- Reutiliza o segredo 'avalia_cron_secret' já criado no Vault por schedule-send.sql (mesmo CRON_SECRET).
--
-- A cada 5 minutos (mesma cadência da recuperação de eventos financeiros e da retomada de troca de
-- plano): a criação incerta é quase sempre falha temporária do provedor (timeout/5xx) cuja cobrança
-- costuma aparecer na busca em minutos — e, enquanto não aparece, a compra fica travada em
-- 'unconfirmed' sem o cliente conseguir pagar. O custo é baixo: seleção leve e no máximo 10
-- reconciliações por execução, cada uma é só uma busca no provedor (nunca uma criação), protegida
-- pela reserva com token do claim.

select cron.schedule(
  'avalia-pack-purchases',
  '*/5 * * * *',
  $$
  select net.http_post(
    url := 'https://<SEU-DOMINIO>/api/jobs/pack-purchases',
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
-- Remover:             select cron.unschedule('avalia-pack-purchases');
