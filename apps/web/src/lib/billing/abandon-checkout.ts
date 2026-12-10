import "server-only";
// Descarte do checkout não concluído (M1 da auditoria E5.1, E9): encerra a linha `pending`
// de billing_subscriptions quando o checkout está comprovadamente abandonado — sem reserva
// vigente e sem criação recente no provedor (marcador > 1h, mesmo critério do
// clear_checkout_creation manual). Uma linha `pending` nunca tem provider_subscription_id
// (o link vira a linha para 'active'), então nada fica órfão no provedor. O `pending_plan`
// deste checkout é limpo junto (destrava o `pending_plan_conflict`), salvo se houver troca
// de plano aberta. O que o descarte NÃO restaura: o vínculo da troca de plano (`not_linked`
// permanece até o próximo pagamento mensal reativar a linha antiga — a tela diz isso).
//
// Chamado pela ação de servidor da tela /planos. Sem chamada ao provedor.

import type { AdminClient } from "@/lib/supabase/admin";

export type AbandonCheckoutResult =
  | { status: "abandoned" }
  | {
      status: "refused";
      reason: "not_open" | "in_progress" | "too_recent" | "unknown_business";
    }
  | { status: "retry"; reason: string };

export async function abandonPendingCheckout(
  admin: AdminClient,
  input: { businessId: string },
): Promise<AbandonCheckoutResult> {
  const { data, error } = await admin.rpc("abandon_pending_checkout", {
    p_business_id: input.businessId,
  });
  if (error) return { status: "retry", reason: `abandon_pending_checkout: ${error.code ?? "erro"}` };
  if (data === "ok") return { status: "abandoned" };
  if (typeof data !== "string") {
    return { status: "retry", reason: "abandon_pending_checkout sem resultado" };
  }
  return { status: "refused", reason: data };
}
