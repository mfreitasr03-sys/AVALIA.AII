import "server-only";
// Job de retomada da sincronização de troca de plano (C4b-1, E3). Até aqui, uma sincronização que
// ficava pendente (timeout, rede, 5xx ou leitura divergente no Asaas) só andava se alguém chamasse
// syncPlanChange manualmente por código; este job encontra essas pendências e as retoma sozinho.
//
// Seleção (espelha o que claim_plan_change_sync aceita reservar):
//   sync_state = 'pending' e status em (requested, synced, reverting, applied) — sync_state 'done'
//     está fora (retomar concluída é no-op) e 'failed' também: recusa definitiva do provedor é
//     recuperação manual (retry_plan_change_sync, docs/billing.md), nunca automática;
//   sem reserva vigente (sync_locked_until nulo ou vencido);
//   última atividade há pelo menos 5 minutos (updated_at): não colide com a tentativa original
//     ainda em voo (a reserva é de 120s) nem tenta de novo em laço quente logo após uma falha.
//
// Concorrência: a trava real é a reserva com token (fencing) de claim_plan_change_sync. Duas
// execuções simultâneas deste job — ou o job contra qualquer outro chamador de syncPlanChange —
// nunca sincronizam o mesmo pedido ao mesmo tempo: quem perde a reserva recebe 'in_progress' e
// não chama o provedor. A quarentena de reversão incerta (pedido 'applied') continua valendo:
// claim devolve 'quarantine' sem reservar e sem efeito financeiro, e o job só contabiliza.

import type { AdminClient } from "@/lib/supabase/admin";
import { syncPlanChange } from "./plan-change";
import type { BillingProvider } from "./types";

/** Máximo de sincronizações retomadas por execução (cada uma faz PUT + leituras no provedor). */
export const PLAN_CHANGE_SYNC_BATCH = 10;
/** Idade mínima da última atividade para retomar: margem sobre a reserva de 120s do claim. */
export const PLAN_CHANGE_SYNC_MIN_AGE_MS = 5 * 60_000;

export type PlanChangeSyncSummary = {
  selected: number;
  done: number;
  pending: number;
  failed: number;
  inProgress: number;
  quarantine: number;
  nothing: number;
  errors: number;
};

export async function resumePendingPlanChangeSyncs(
  admin: AdminClient,
  provider: () => BillingProvider,
  options: { limit?: number; minAgeMs?: number; budgetMs?: number; now?: () => number } = {},
): Promise<PlanChangeSyncSummary> {
  const limit = options.limit ?? PLAN_CHANGE_SYNC_BATCH;
  const minAgeMs = options.minAgeMs ?? PLAN_CHANGE_SYNC_MIN_AGE_MS;
  const now = options.now ?? Date.now;
  const startedAt = now();
  const nowIso = new Date(startedAt).toISOString();
  const cutoffIso = new Date(startedAt - minAgeMs).toISOString();

  const { data, error } = await admin
    .from("subscription_plan_changes")
    .select("id")
    .eq("sync_state", "pending")
    .in("status", ["requested", "synced", "reverting", "applied"])
    .or(`sync_locked_until.is.null,sync_locked_until.lte.${nowIso}`)
    .lte("updated_at", cutoffIso)
    .order("updated_at", { ascending: true })
    .limit(limit);
  if (error) throw new Error(`subscription_plan_changes: ${error.code ?? error.message}`);

  const summary: PlanChangeSyncSummary = {
    selected: data?.length ?? 0,
    done: 0,
    pending: 0,
    failed: 0,
    inProgress: 0,
    quarantine: 0,
    nothing: 0,
    errors: 0,
  };
  const deadline = startedAt + (options.budgetMs ?? 40_000);
  let attempted = 0;
  for (const row of data ?? []) {
    if (attempted > 0 && now() >= deadline) break; // restante fica para a próxima execução
    attempted += 1;
    try {
      const result = await syncPlanChange(admin, provider, row.id);
      switch (result.sync) {
        case "done":
          summary.done += 1;
          break;
        case "pending":
          summary.pending += 1;
          break;
        case "failed":
          summary.failed += 1;
          break;
        case "in_progress":
          summary.inProgress += 1;
          break;
        case "quarantine":
          summary.quarantine += 1;
          break;
        case "nothing":
          summary.nothing += 1;
          break;
      }
    } catch {
      // syncPlanChange converte as falhas conhecidas em SyncResult; uma exceção aqui é inesperada.
      // Conta como erro deste pedido e segue para o próximo: uma sync não aborta as demais.
      summary.errors += 1;
    }
  }
  return summary;
}
