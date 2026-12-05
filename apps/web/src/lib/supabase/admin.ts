import "server-only";
import { createClient as createSupabaseClient } from "@supabase/supabase-js";
import type { Database } from "@/types/database";
import { getSupabaseEnv } from "@/lib/env";

/**
 * Client com service role: ignora RLS. Use só no servidor, sempre filtrando por business_id
 * obtido da sessão do usuário (ou do webhook validado). Nunca exponha ao navegador.
 */
export function createAdminClient() {
  const { url } = getSupabaseEnv();
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!serviceRoleKey) throw new Error("Defina SUPABASE_SERVICE_ROLE_KEY no ambiente do servidor.");
  return createSupabaseClient<Database>(url, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

export type AdminClient = ReturnType<typeof createAdminClient>;
