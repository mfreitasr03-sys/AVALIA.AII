import "server-only";
// Job de recuperação da fila de eventos financeiros (C3d). Retoma eventos pendentes (falha temporária,
// vínculo ainda ausente, reserva expirada) com o mesmo processador do webhook e informa o que precisa de
// atenção humana. Concorrência: claim_billing_events (SKIP LOCKED + lock_token) — duas execuções
// simultâneas nunca processam o mesmo evento, e apply_payment_event é idempotente por pagamento/evento.
//
// Separação:
//   retrying        → falha recuperável; volta a ser tentada na próxima execução (até o limite)
//   exhausted       → tentativas esgotadas; claim não pega mais. Corrigida a causa, reabrir manualmente
//                     com requeue_billing_event(id) (docs/billing.md)
//   reconciliation  → concluído com reconcile_*/rejected_*; conciliação manual, sem efeito em créditos

import type { AdminClient } from "@/lib/supabase/admin";
import type { BillingProvider } from "./types";
import { BILLING_PROVIDER, processPendingBillingEvents, type ProcessSummary } from "./process-events";

export const RECOVERY_BATCH = 25;

export type Attention = { retrying: number; exhausted: number; reconciliation: number };
export type RecoverySummary = ProcessSummary & { batches: number; attention: Attention };

export async function recoverBillingEvents(
  admin: AdminClient,
  provider: () => BillingProvider,
  options: { batch?: number; budgetMs?: number; now?: () => number } = {},
): Promise<RecoverySummary> {
  const batch = options.batch ?? RECOVERY_BATCH;
  const now = options.now ?? Date.now;
  const deadline = now() + (options.budgetMs ?? 40_000);
  const total: ProcessSummary = { claimed: 0, finished: 0, failed: 0, lost: 0 };
  let batches = 0;

  // Novo lote só se o anterior veio cheio e TODO concluído: um evento que falhou é liberado na hora e
  // seria reservado de novo no lote seguinte, gastando várias tentativas na mesma execução.
  for (;;) {
    const s = await processPendingBillingEvents(admin, provider, { limit: batch });
    batches += 1;
    total.claimed += s.claimed;
    total.finished += s.finished;
    total.failed += s.failed;
    total.lost += s.lost;
    if (s.claimed < batch || s.failed > 0 || s.lost > 0 || now() >= deadline) break;
  }

  return { ...total, batches, attention: await countAttention(admin) };
}

async function countAttention(admin: AdminClient): Promise<Attention> {
  const result: Attention = { retrying: 0, exhausted: 0, reconciliation: 0 };
  for (const kind of Object.keys(result) as (keyof Attention)[]) {
    const { count, error } = await admin
      .from("billing_events_attention")
      .select("id", { count: "exact", head: true })
      .eq("provider", BILLING_PROVIDER)
      .eq("attention", kind);
    if (error) throw new Error(`billing_events_attention: ${error.code ?? error.message}`);
    result[kind] = count ?? 0;
  }
  return result;
}
