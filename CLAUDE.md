# CLAUDE.md — Anota.Ai

## O que é este projeto
Micro SaaS brasileiro que automatiza o pedido de avaliação no Google via WhatsApp
para salões, barbearias, clínicas de estética e consultórios odontológicos.
Planos: Essencial R$ 29,90/mês (20 mensagens) e Profissional R$ 59,90/mês (50 mensagens), com pacotes adicionais; trial de 7 dias e 10 mensagens, sem cartão (RN-19 em docs/spec.md).

A fonte de verdade do produto é `docs/spec.md`. Em caso de conflito entre este
arquivo e a spec, a spec vence — e este arquivo deve ser corrigido.

## Stack
- Monorepo pnpm: `apps/web` (Next.js) + `packages/shared` (tipos e constantes) + `supabase/`
- Next.js 14 (App Router) + TypeScript + Tailwind CSS + shadcn/ui (PWA responsivo)
- Supabase: Postgres + Auth + Edge Functions + pg_cron (jobs agendados)
- Z-API (WhatsApp) no MVP — uma instância por negócio, conectada por QR code; migrar para a API oficial da Meta depois
- Asaas (assinatura/cobrança) — código isolado em `lib/billing` (contrato em `lib/billing/types.ts`, implementação em `lib/billing/asaas.ts`; ver `docs/billing.md`)
- Google Places API (New) — busca do perfil e contagem diária de avaliações
- Deploy: Vercel (web) + Supabase Cloud

## Princípios de código
- TypeScript estrito (sem `any`)
- Server Components por padrão; Client Components só quando necessário
- Validação com Zod em toda entrada (forms + API + webhooks)
- Nunca commitar segredos — usar `.env.local`
- Componentes pequenos e reutilizáveis em `src/components/ui/`
- Nomes em inglês no código; textos de UI em português (pt-BR)
- Telefones sempre normalizados para E.164 (`+5521999999999`) antes de salvar
- Datas salvas em UTC (`timestamptz`); exibidas em `America/Sao_Paulo`
- Toda tabela com dado de cliente tem `business_id` e RLS ativa

## Estrutura de `apps/web`
src/
├── app/                 # rotas Next.js (App Router)
│   ├── (auth)/          # login, cadastro
│   ├── (app)/           # área logada
│   │   ├── onboarding/  # 4 passos (negócio, Google, mensagem, WhatsApp)
│   │   ├── dashboard/
│   │   ├── clientes/    # atendimentos: lista, novo, importar CSV
│   │   ├── configuracoes/  # negócio, Google, WhatsApp, mensagem
│   │   └── planos/
│   ├── r/[token]/       # redirecionamento do link de avaliação (público)
│   ├── sair/[token]/    # descadastro do cliente final (público)
│   └── api/             # route handlers (inclui webhooks)
├── components/
│   ├── ui/              # shadcn/ui
│   └── features/        # componentes por domínio
├── lib/
│   ├── supabase/        # clients (browser, server, admin)
│   ├── whatsapp/        # integração Z-API
│   ├── google/          # Places API
│   └── billing/         # Asaas
├── types/               # tipos globais
└── hooks/

## Regras de negócio críticas (detalhes e códigos RN em docs/spec.md)
- Disparo: X horas após o atendimento (padrão 2h, configurável de 1h a 48h), só dentro da janela de envio (padrão 9h–20h, seg–sáb)
- Só dispara se o cliente tem WhatsApp válido E consentimento LGPD registrado (checkbox + timestamp)
- Todo cliente atendido recebe o pedido — proibido filtrar por satisfação ou oferecer brinde (política do Google)
- Mesmo telefone: no máximo 1 pedido por negócio a cada 30 dias
- Trial: 7 dias sem cartão. Depois, bloqueia disparo se não assinar
- Planos e créditos: RN-19 (cota por ciclo não acumula; pacote vence em 30 dias; catálogo em `@anota/shared`)
- Limite MVP: 500 disparos/mês por conta (proteção contra abuso)
- Ritmo anti-bloqueio: 1 mensagem a cada 20–45 s por número
- Resposta "SAIR", "PARAR" ou "STOP" descadastra o telefone naquele negócio

## LGPD (obrigatório)
- Registrar consentimento no cadastro do cliente (checkbox + timestamp + origem)
- Endpoint para exclusão de dados do titular (`DELETE /api/clientes/:id`)
- Não armazenar o conteúdo das mensagens — só status (enviado/entregue/lido), template usado e datas
- Dados do cliente final: apenas nome, WhatsApp e data do atendimento (nada de CPF, e-mail ou dados de saúde)
- IP de clique só como hash; logs de clique apagados em 90 dias

## O que NÃO fazer no MVP
- Não integrar com Trinks/Booksy ainda
- Não fazer app mobile nativo (PWA basta)
- Não fazer multi-unidade nem multiusuário
- Não fazer relatórios avançados, NPS ou análise de sentimento
- Não responder avaliações automaticamente

## Comandos
- `pnpm dev` — desenvolvimento
- `pnpm build` — build
- `pnpm lint` — lint
- `pnpm db:push` — migrações Supabase (`supabase/migrations`)
- `pnpm test` — testes (Vitest)

## Fluxo de trabalho com Claude
1. Sempre leia `docs/spec.md` antes de implementar uma feature nova
2. Implemente em incrementos pequenos e testáveis
3. Ao criar ou alterar tabela, crie uma nova migração em `supabase/migrations` (com os GRANTs explícitos da tabela/função: o Supabase não concede mais automaticamente) e atualize `docs/data-model.md`
4. Ao criar endpoint novo, atualize `docs/api.md`
5. Toda regra RN-xx implementada ganha pelo menos um teste em Vitest
6. Rode `pnpm lint`, `pnpm test` e `pnpm build` antes de considerar pronto

## Notas do app web
- Tipos do banco em `apps/web/src/types/database.ts` são escritos à mão; ao criar o projeto Supabase, gere com `supabase gen types`
- `businesses` não aceita INSERT do usuário: o negócio nasce no trigger de signup. O app só faz UPDATE nas colunas liberadas
- `NEXT_PUBLIC_*` são embutidas no build: defina-as no ambiente antes do `pnpm build` (Vercel faz isso)
- `messages`, `whatsapp_connections`, cliques e opt-outs são escritos só pelo servidor (`lib/supabase/admin.ts`, service role), sempre filtrando pelo `business_id` da sessão ou do webhook validado
- Envio: `lib/sending/decide.ts` (regras puras, ordem da spec §5) + `lib/sending/worker.ts` (I/O). Toda regra nova entra no `decide` com teste
- Teste de ponta a ponta sem Docker: `pnpm --filter web test:integration` (Postgres 16 local + migrações + Z-API simulada; a API REST é imitada por `src/test/fake-postgrest.ts`, que cobre só o subconjunto usado pelo servidor)
