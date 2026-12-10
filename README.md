# Avalia.AI

Gestão de reputação e avaliações para negócios locais: salões, barbearias, clínicas de estética e consultórios odontológicos.

O Avalia.AI envia, pelo WhatsApp do próprio estabelecimento, um pedido de avaliação no Google para cada cliente atendido, algumas horas depois do atendimento. O dono acompanha no painel quantas mensagens saíram, quantos clientes clicaram no link e quantas avaliações novas apareceram no Google.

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

Next.js 14 · TypeScript · Tailwind · shadcn/ui · Supabase · Z-API · Asaas (cobrança, em `lib/billing`) · Google Places API · Vercel

## Estado do MVP — fechamento da etapa (2026-12-05)

Ponto único de retomada. Referência: `main` em `d97a2d98e44e35be9a67c135772ccb3071e8af6d` (merge do PR #17).
Código implementado e testado localmente **não** equivale a integração homologada nem a produção validada.

### Implementado (integrado na `main`)

| PR | Entrega |
| --- | --- |
| #1–#2 | Estrutura, schema inicial, scaffold Next.js, auth Supabase, onboarding de 4 passos |
| #3–#4 | Disparo via WhatsApp (Z-API), clientes, cron de envio; privacidade do webhook |
| #5–#6 | Catálogo de planos/pacotes e motor de créditos (RN-19) |
| #7–#11 | Cliente Asaas (`BillingProvider`), regras de pagamento no banco, fila de eventos, normalização, webhook |
| #12 | Recuperação da fila de eventos de cobrança (C3d, job protegido por `CRON_SECRET`) |
| #13 | Início da assinatura com checkout idempotente (C4a) |
| #14 | Troca de plano agendada com quarentena, reabertura e auditoria (C4b-1) |
| #15–#16 | Roteiro de homologação no sandbox (`docs/asaas-sandbox-homologation.md`) |
| #17 | Retenção LGPD de `click_events` por 90 dias (`purge_click_events`) — **implementada, não ativada remotamente** |

Detalhes: `docs/billing.md`, `docs/data-model.md`, `docs/api.md`.

### Evidências disponíveis (locais, registradas nos PRs)

- Banco: `scripts/test-db.sh` (Postgres 16 local) com `supabase/tests/*.sql`, incluindo corridas multissessão; suíte completa OK no PR #17.
- Unitários (Vitest): 226/226. Integração (`pnpm --filter web test:integration`, Asaas e PostgREST simulados): 100/100.
- `tsc`, `pnpm lint` e `pnpm build` OK no PR #17.
- Nenhuma evidência de sandbox Asaas, Supabase remoto ou produção existe até aqui.

### Pendências

**Homologação (Asaas sandbox)** — ainda não executada. Testes priorizados: T1a/T1b, T2, T4a/T4b, T5, T6a/T6b, T10,
T3a, T7; adiados: T9, T4c (ver `docs/asaas-sandbox-homologation.md`, seções 3–7).

**Implementação dependente da homologação**

- C4b-2 e C4b-3: cancelamento (`cancel_at`, `endDate`, remoção/restauração de cobranças, reversão, efetivação) e eventos `SUBSCRIPTION_*`.
- C4d: bloqueio no `decide.ts` para pacotes após o fim da assinatura; jobs de expiração e tolerância.
- C4f: eventos tardios de assinaturas antigas.
- Limpeza restante: mensagens `skipped_stale` > 72 h e contas excluídas.

**Infraestrutura e produção** — nada executado remotamente:

- migrations ainda não aplicadas no Supabase remoto (inclusive `20261213000000_click_events_retention.sql`);
- agendamentos `supabase/cron/schedule-*.sql` ainda não executados;
- variáveis de ambiente de produção e webhook do Asaas ainda não configurados;
- deploy e teste ponta a ponta ainda pendentes.

**Decisões de produto em aberto**

- Forma de pagamento recorrente (depende do sandbox; cartão bloqueado para troca de valor até validar a tokenização).
- Telas de planos e de troca de plano.
- Página `/sair/[token]` (depende de ajuste no texto do rodapé).
- Pontos em aberto de `docs/spec.md` §7: domínio do link curto, modelo de conta da Z-API e custo, revisão jurídica dos Termos.

### Critérios para considerar o MVP operacionalmente concluído

1. Testes priorizados do roteiro aprovados no sandbox, com evidências mascaradas registradas.
2. C4b-2, C4b-3 e C4d integrados, com testes SQL, unitários e de integração passando.
3. Decisões de produto acima resolvidas e documentadas.
4. Migrations aplicadas no Supabase remoto com autorização e conferidas por `list_migrations`.
5. Agendamentos ativos (envio, eventos de cobrança, retenção) com primeira execução verificada.
6. Deploy feito e fluxo ponta a ponta validado: cadastro → trial → atendimento → mensagem → clique → assinatura → pagamento confirmado → franquia.

### Sequência de retomada (planejamento; cada passo exige autorização própria)

1. Preparar ambiente seguro de execução (máquina do operador).
2. Configurar o acesso ao Asaas Sandbox por variáveis de ambiente (`ASAAS_API_KEY`, `ASAAS_BASE_URL`, `ASAAS_WEBHOOK_TOKEN`), sem expor a chave.
3. Preparar o receptor de webhooks (endpoint + túnel).
4. Executar os testes priorizados do roteiro de homologação.
5. Registrar as evidências mascaradas.
6. Concluir C4b-2 e C4b-3 conforme os resultados.
7. Resolver C4d e as decisões de produto pendentes.
8. Aplicar as migrations autorizadas no Supabase.
9. Configurar os agendamentos.
10. Fazer o deploy e a validação ponta a ponta.
