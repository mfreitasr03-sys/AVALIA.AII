# apps/web

App Next.js 14 (App Router) do Anota.Ai: frontend PWA + route handlers + webhooks.

Ainda não gerado. Próximo passo (dentro desta pasta):

```bash
pnpm create next-app@14 . --ts --tailwind --eslint --app --src-dir --import-alias "@/*"
pnpm dlx shadcn@latest init
pnpm add @supabase/supabase-js @supabase/ssr zod stripe libphonenumber-js
pnpm add -D vitest
pnpm add @anota/shared --workspace
```

Siga a estrutura de pastas descrita no `CLAUDE.md` da raiz.
