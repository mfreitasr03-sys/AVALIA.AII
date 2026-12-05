// Variáveis públicas precisam ser lidas pelo nome literal para o Next.js embuti-las no bundle do navegador.
export function getSupabaseEnv(): { url: string; anonKey: string } {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
  if (!url || !anonKey) {
    throw new Error("Defina NEXT_PUBLIC_SUPABASE_URL e NEXT_PUBLIC_SUPABASE_ANON_KEY em apps/web/.env.local");
  }
  return { url, anonKey };
}

export function getAppUrl(): string {
  return process.env.NEXT_PUBLIC_APP_URL ?? "http://localhost:3000";
}

/** Variáveis só do servidor usadas pelo envio. Lidas sob demanda para não quebrar o build. */
export function getServerConfig() {
  return {
    zapiBaseUrl: process.env.ZAPI_BASE_URL ?? "https://api.z-api.io",
    zapiClientToken: process.env.ZAPI_CLIENT_TOKEN || undefined,
    zapiWebhookSecret: process.env.ZAPI_WEBHOOK_SECRET || undefined,
    cronSecret: process.env.CRON_SECRET || undefined,
    clickIpHashSalt: process.env.CLICK_IP_HASH_SALT || undefined,
    shortLinkBase: process.env.NEXT_PUBLIC_SHORT_LINK_BASE ?? getAppUrl(),
  };
}
