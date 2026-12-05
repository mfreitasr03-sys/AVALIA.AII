import type { NextRequest } from "next/server";
import { updateSession } from "@/lib/supabase/middleware";

export async function middleware(request: NextRequest) {
  return updateSession(request);
}

export const config = {
  // Tudo, menos arquivos estáticos, o link curto (/r) e as rotas chamadas pela Z-API e pelo cron,
  // que não usam sessão e não devem pagar a consulta de autenticação.
  matcher: ["/((?!_next/static|_next/image|favicon.ico|r/|api/webhooks/|api/jobs/|.*\\.(?:svg|png|jpg|jpeg|gif|webp|ico)$).*)"],
};
