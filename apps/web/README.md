# apps/web

App Next.js 14 (App Router) do Avalia.AI: frontend PWA, Server Actions e route handlers.

## Rodar localmente

```bash
# na raiz do monorepo
pnpm install
cp .env.example apps/web/.env.local   # preencha NEXT_PUBLIC_SUPABASE_URL e NEXT_PUBLIC_SUPABASE_ANON_KEY
pnpm db:push                          # aplica supabase/migrations no seu projeto Supabase
pnpm dev                              # http://localhost:3000
```

No painel do Supabase, em Authentication → URL Configuration, adicione
`http://localhost:3000/api/auth/callback` às Redirect URLs.

## O que existe

| Rota | O que faz |
| --- | --- |
| `/cadastro` | Cria a conta; o trigger de signup cria o negócio e o trial de 7 dias |
| `/login` | Entra e leva ao `/onboarding` (pendente) ou ao `/dashboard` |
| `/onboarding` | 4 passos: negócio, Google, mensagem, WhatsApp (opcional) |
| `/dashboard` | Placeholder com dias restantes de trial |
| `/api/auth/callback` | Confirmação de e-mail |

O middleware (`src/middleware.ts`) renova a sessão e bloqueia `/dashboard` e `/onboarding` sem login.

## Comandos

- `pnpm --filter web dev | build | lint | test | typecheck`
