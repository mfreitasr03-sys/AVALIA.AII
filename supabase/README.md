# Supabase — Avalia.AI

## Migrations (`migrations/`)

As migrations em `supabase/migrations/` são aplicadas no banco de produção
pela integração GitHub do Supabase a cada merge na `main`. Migration já
aplicada nunca é editada: qualquer correção é uma migration nova.

## Jobs agendados (`cron/`)

Os arquivos em `supabase/cron/` **não** são aplicados pela integração. Os
jobs são criados manualmente no banco:

- Os 3 jobs SQL de limpeza LGPD (`schedule-cleanup.sql`) são criados
  manualmente.
- Os 6 jobs HTTP (demais arquivos `schedule-*.sql`) só são criados depois
  que o domínio real e o `CRON_SECRET` estiverem configurados.

## Testes (`tests/`)

`supabase/tests/` contém as suítes SQL locais, executadas por
`scripts/test-db.sh`. Não vão para produção.
