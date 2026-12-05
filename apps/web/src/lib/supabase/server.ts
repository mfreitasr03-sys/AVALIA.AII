import { createServerClient } from "@supabase/ssr";
import { cookies } from "next/headers";
import type { Database } from "@/types/database";
import { getSupabaseEnv } from "@/lib/env";

/** Client para Server Components, Server Actions e Route Handlers (sessão do usuário, sujeito a RLS). */
export function createClient() {
  // cookies() primeiro: marca a rota como dinâmica antes de qualquer outra leitura.
  const cookieStore = cookies();
  const { url, anonKey } = getSupabaseEnv();

  return createServerClient<Database>(url, anonKey, {
    cookies: {
      getAll() {
        return cookieStore.getAll();
      },
      setAll(cookiesToSet) {
        try {
          cookiesToSet.forEach(({ name, value, options }) => cookieStore.set(name, value, options));
        } catch {
          // Chamado de um Server Component: a sessão é renovada pelo middleware.
        }
      },
    },
  });
}
