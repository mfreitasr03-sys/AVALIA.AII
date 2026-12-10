import { createHash } from "node:crypto";

const BOT_PATTERN =
  /bot|crawler|spider|preview|facebookexternalhit|whatsapp|telegram|slack|discord|skype|linkedin|google-?inspection|headless/i;

/** Pré-visualizadores de link (o próprio WhatsApp abre o link para gerar a prévia) não contam como clique. */
export function isBotUserAgent(userAgent: string | null): boolean {
  if (!userAgent) return true;
  return BOT_PATTERN.test(userAgent);
}

/** Hash do IP com sal: permite deduplicar sem guardar o IP (LGPD). */
export function hashIp(ip: string | null, salt: string | undefined): string | null {
  if (!ip || !salt) return null;
  return createHash("sha256").update(`${salt}:${ip}`).digest("hex");
}

export function clientIpFrom(headers: Headers): string | null {
  const forwarded = headers.get("x-forwarded-for");
  if (forwarded) return forwarded.split(",")[0]?.trim() || null;
  return headers.get("x-real-ip");
}

export function withUtm(url: string): string {
  const target = new URL(url);
  target.searchParams.set("utm_source", "whatsapp");
  target.searchParams.set("utm_medium", "avalia_ai");
  target.searchParams.set("utm_campaign", "pedido_avaliacao");
  return target.toString();
}
