import "server-only";
// Job do ciclo de vida da assinatura (C4d): chama run_subscription_lifecycle() no banco, que faz as
// transições vencidas da RN-16 (trialing → expired; past_due além da tolerância → canceled, encerrando
// a linha ativa do histórico para destravar a reassinatura) e descarta paused_billing com mais de 72h
// (skipped_stale). Toda a regra vive no SQL (testes em supabase/tests/lifecycle.sql); aqui é só I/O.

import type { AdminClient } from "@/lib/supabase/admin";

export type LifecycleSummary = {
  trialExpired: number;
  graceCanceled: number;
  billingRowsEnded: number;
  stalePaused: number;
  /** Cancelamentos a pedido finalizados nesta varredura (C4b-2, E7). */
  cancelFinalized: number;
};

export async function runSubscriptionLifecycle(admin: AdminClient): Promise<LifecycleSummary> {
  const { data, error } = await admin.rpc("run_subscription_lifecycle");
  if (error) throw new Error(`run_subscription_lifecycle: ${error.code ?? error.message}`);
  const row = data?.[0];
  return {
    trialExpired: row?.trial_expired ?? 0,
    graceCanceled: row?.grace_canceled ?? 0,
    billingRowsEnded: row?.billing_rows_ended ?? 0,
    stalePaused: row?.stale_paused ?? 0,
    cancelFinalized: row?.cancel_finalized ?? 0,
  };
}
