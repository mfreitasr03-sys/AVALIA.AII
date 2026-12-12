import { canonicalPhoneBR } from "@avalia/shared";
import type { AdminClient } from "@/lib/supabase/admin";

/**
 * Formas sob as quais um SAIR deste telefone pode estar gravado em opt_outs:
 * a canônica (forma gravada por register_opt_out e pelo backfill da E12v.2),
 * a variante legada sem o 9º dígito (linha inserida fora das RPCs) e a forma
 * exata do cadastro. Lista fechada e pequena de propósito: a checagem é uma
 * consulta dirigida, nunca "todos os opt-outs do negócio" — o PostgREST corta
 * a resposta no teto de linhas (padrão 1000) e um SAIR fora da página viraria
 * "sem opt-out" (ALTO-1 da auditoria da E12v.2).
 */
export function optOutPhoneForms(phoneE164: string): string[] {
  const forms = new Set<string>();
  const canonical = canonicalPhoneBR(phoneE164);
  if (canonical) {
    forms.add(canonical);
    // Celular brasileiro canônico (+55 DDD 9 + 8 dígitos): a forma antiga sem
    // o 9 é o mesmo assinante. Fixo e estrangeiro não têm variante.
    const mobile = /^\+55(\d{2})9(\d{8})$/.exec(canonical);
    if (mobile) forms.add(`+55${mobile[1]}${mobile[2]}`);
  }
  const raw = phoneE164.trim();
  if (raw) forms.add(raw);
  return [...forms];
}

/**
 * O telefone pediu para sair (SAIR) neste negócio? Casamento canônico dos
 * dois lados: cadastro com o 9 casa com SAIR gravado sem o 9 e vice-versa.
 * Erro de leitura lança — nunca vira "sem opt-out" (quem chama devolve a
 * mensagem para a fila em vez de enviar).
 */
export async function isOptedOut(
  admin: AdminClient,
  businessId: string,
  phoneE164: string,
): Promise<boolean> {
  const forms = optOutPhoneForms(phoneE164);
  // Sem forma identificável não há como provar que não houve SAIR: barra.
  if (forms.length === 0) return true;
  const { data, error } = await admin
    .from("opt_outs")
    .select("phone_e164")
    .eq("business_id", businessId)
    .in("phone_e164", forms)
    .limit(1);
  if (error) throw new Error(`opt_outs.select: ${error.message}`);
  return (data ?? []).length > 0;
}
