import "server-only";
// Cancelamento local da assinatura (C4b-2, E7): pedido e reversão, só no banco.
// A efetivação no provedor (PUT de endDate, remoção de cobranças futuras, limpeza do endDate
// na reversão) é a C4b-3 (E8) — este serviço não chama o provedor.
//
// requestCancellation: grava o pedido (cancel_requested_at + cancel_at = fim do ciclo pago).
// O envio continua até a finalização; a assinatura só vira 'canceled' no lifecycle, quando o
// provedor confirmar a efetivação (cancel_provider_confirmed_at, E8) e cancel_at for alcançado.
// revertCancellation: limpa o pedido + cancel_at; MANTÉM cancel_provider_confirmed_at para a
// E8 saber que o provedor ainda tem endDate a limpar. Recusa 'effectuation_in_progress'
// enquanto a trava de 120 s da efetivação estiver vigente (M-1 da auditoria E8, mitigação E9:
// a reversão nesse instante deixaria o endDate estranho no provedor sem compensação).

import type { AdminClient } from "@/lib/supabase/admin";

export type RequestCancellationResult =
  | { status: "requested"; cancelAt: string }
  | { status: "duplicate"; cancelAt: string }
  | { status: "refused"; reason: "not_active" | "cancel_requested" | "not_linked" | "unknown_business" }
  | { status: "retry"; reason: string };

export type RevertCancellationResult =
  | { status: "reverted" }
  | {
      status: "refused";
      reason: "not_requested" | "already_canceled" | "unknown_business" | "effectuation_in_progress";
    }
  | { status: "retry"; reason: string };

export async function requestCancellation(
  admin: AdminClient,
  input: { businessId: string },
): Promise<RequestCancellationResult> {
  const { data, error } = await admin.rpc("request_subscription_cancellation", {
    p_business_id: input.businessId,
  });
  if (error) return { status: "retry", reason: `request_subscription_cancellation: ${error.code ?? "erro"}` };
  const row = data?.[0];
  if (!row) return { status: "retry", reason: "request_subscription_cancellation sem resultado" };
  // ok/duplicate sempre trazem cancel_at (a função SQL só devolve null nas recusas).
  if (row.status === "ok") return { status: "requested", cancelAt: row.cancel_at! };
  if (row.status === "duplicate") return { status: "duplicate", cancelAt: row.cancel_at! };
  return { status: "refused", reason: row.status };
}

export async function revertCancellation(
  admin: AdminClient,
  input: { businessId: string },
): Promise<RevertCancellationResult> {
  const { data, error } = await admin.rpc("revert_subscription_cancellation", {
    p_business_id: input.businessId,
  });
  if (error) return { status: "retry", reason: `revert_subscription_cancellation: ${error.code ?? "erro"}` };
  if (data === "ok") return { status: "reverted" };
  if (typeof data !== "string") return { status: "retry", reason: "revert_subscription_cancellation sem resultado" };
  return { status: "refused", reason: data };
}
