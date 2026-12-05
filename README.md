# Anota.Ai

Gestão de reputação e avaliações para negócios locais: salões, barbearias, clínicas de estética e consultórios odontológicos.

O Anota.Ai envia, pelo WhatsApp do próprio estabelecimento, um pedido de avaliação no Google para cada cliente atendido, algumas horas depois do atendimento. O dono acompanha no painel quantas mensagens saíram, quantos clientes clicaram no link e quantas avaliações novas apareceram no Google.

**Planos:** Essencial R$ 29,90/mês (20 mensagens) · Profissional R$ 59,90/mês (50 mensagens) · pacotes adicionais · trial de 7 dias e 10 mensagens, sem cartão.

## Estrutura

```
avalia.aii/
├── CLAUDE.md                  # instruções para o Claude Code
├── README.md
├── .env.example               # variáveis de ambiente
├── docs/
│   ├── spec.md                # especificação funcional (fonte de verdade)
│   ├── data-model.md          # modelo de dados
│   ├── api.md                 # endpoints, webhooks e jobs
│   └── templates-whatsapp.md  # textos dos templates
├── apps/
│   └── web/                   # Next.js 14 (frontend + PWA + route handlers)
├── packages/
│   └── shared/                # tipos, enums e constantes de negócio
└── supabase/
    └── migrations/            # schema do banco (Postgres + RLS)
```

O backend do MVP é o próprio Next.js (route handlers) + Supabase (Auth, Postgres, Edge Functions e pg_cron). Não há um serviço `apps/api` separado.

## Como rodar (após o scaffold do `apps/web`)

```bash
pnpm install
cp .env.example apps/web/.env.local   # preencher as chaves
pnpm db:push                          # aplica supabase/migrations
pnpm dev
```

## Stack

Next.js 14 · TypeScript · Tailwind · shadcn/ui · Supabase · Z-API · Stripe · Google Places API · Vercel
