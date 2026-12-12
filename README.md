# Avalia.AI

Gestão de reputação e avaliações para negócios locais: salões, barbearias, clínicas de estética e consultórios odontológicos.

O Avalia.AI envia, pelo WhatsApp do próprio estabelecimento, um pedido de avaliação no Google para cada cliente atendido, algumas horas depois do atendimento. O dono acompanha no painel quantas mensagens saíram, quantos clientes clicaram no link e quantas avaliações novas apareceram no Google.

**Planos:** Essencial R$ 29,90/mês (20 mensagens) · Profissional R$ 59,90/mês (50 mensagens) · pacotes adicionais · trial de 7 dias e 10 mensagens, sem cartão.

## Estrutura

```
Avalia.AI/
├── CLAUDE.md                  # instruções para o Claude Code
├── README.md
├── .env.example               # variáveis de ambiente
├── docs/
│   ├── spec.md                # especificação funcional (fonte de verdade)
│   ├── data-model.md          # modelo de dados
│   ├── api.md                 # endpoints, webhooks e jobs
│   ├── billing.md             # cobrança e assinaturas (Asaas)
│   ├── asaas-sandbox-homologation.md  # homologação Asaas sandbox
│   └── templates-whatsapp.md  # textos dos templates
├── apps/
│   └── web/                   # Next.js 14 (frontend + PWA + route handlers)
├── packages/
│   └── shared/                # tipos, enums e constantes de negócio
└── supabase/
    └── migrations/            # schema do banco (Postgres + RLS)
```

O backend do MVP é o próprio Next.js (route handlers) + Supabase (Auth, Postgres, Edge Functions e pg_cron). Não há um serviço `apps/api` separado.

## Documentação

- [Especificação funcional](docs/spec.md) — fonte de verdade do produto
- [Templates de WhatsApp](docs/templates-whatsapp.md) — textos dos templates de mensagem
- [Modelo de dados](docs/data-model.md) — schema, entidades e relacionamentos
- [API](docs/api.md) — endpoints, webhooks e jobs
- [Cobrança](docs/billing.md) — assinaturas e cobrança via Asaas
- [Homologação Asaas sandbox](docs/asaas-sandbox-homologation.md) — validação do ciclo de pagamentos

Índice completo: [docs/README.md](docs/README.md).

## Como rodar (após o scaffold do `apps/web`)

```bash
pnpm install
cp .env.example apps/web/.env.local   # preencher as chaves
pnpm db:push                          # aplica supabase/migrations
pnpm dev
```

## Stack

Next.js 14 · TypeScript · Tailwind · shadcn/ui · Supabase · WhatsApp oficial (Meta) · Asaas (cobrança, em `lib/billing`) · Google Places API · Vercel

## Status

**Atualizado em 2026-12-11.**

**No ar em produção, em fase de POC com cliente.**

- Homologação de pagamentos (Asaas sandbox) aprovada: ciclo completo de assinatura, troca de plano, cancelamento e expiração validados com testes.
- Banco de produção aplicado (33 migrations) e 9 agendamentos ativos executando: envio, cobrança, ciclo de assinatura e limpezas LGPD.
- Cobrança ligada ao Asaas com webhook ativo; cartão de crédito como forma de pagamento padrão.
- WhatsApp: migração para a API oficial da Meta em andamento (Avalia.AI como Tech Provider); opt-out respondendo SAIR.
- Governança: especificação antes de código, testes reais antes do merge e auditoria independente por etapa.
