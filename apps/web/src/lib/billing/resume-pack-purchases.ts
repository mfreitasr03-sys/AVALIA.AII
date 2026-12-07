import "server-only";
// Job de retomada das compras de pacote com criação incerta (C4e). Uma compra cuja criação de
// cobrança ficou sem confirmação (timeout, rede, 5xx no Asaas) nunca é recriada pelo serviço — ela
// só anda quando a cobrança aparece na busca pela referência. Este job encontra essas compras e as
// reconcilia sozinho (reconcilePackPurchase: busca → valida → vincula; nunca cria).
//
// Seleção:
//   status = 'pending', sem cobrança vinculada e com o marcador de criação gravado
//     (charge_create_started_at não nulo) — compra pendente SEM marcador é uma tentativa que ainda
//     não chamou o provedor (ou cuja marcação foi limpa na conciliação manual): não é deste job;
//   marcador com pelo menos 5 minutos — margem sobre a reserva de 120s e sobre a consistência da
//     busca do provedor, para não disputar com a tentativa original ainda em voo;
//   sem reserva vigente (purchase_locked_until nulo ou vencido).
//
// Concorrência: a trava real é a reserva com token (fencing) de claim_pack_purchase. Duas execuções
// simultâneas deste job — ou o job contra uma nova tentativa de purchasePack do mesmo negócio —
// nunca vinculam a mesma compra ao mesmo tempo: quem perde a reserva recebe 'in_progress' e não
// chama o provedor. Se a cobrança nunca aparecer, a compra segue 'unconfirmed' execução após
// execução (sem custo além de uma busca) até a conciliação manual (clear_pack_charge_creation).

import type { AdminClient } from "@/lib/supabase/admin";
import { reconcilePackPurchase } from "./pack-purchase";
import type { BillingProvider } from "./types";

/** Máximo de compras reconciliadas por execução (cada uma faz uma busca no provedor). */
export const PACK_PURCHASE_RESUME_BATCH = 10;
/** Idade mínima do marcador para retomar: margem sobre a reserva de 120s do claim. */
export const PACK_PURCHASE_RESUME_MIN_AGE_MS = 5 * 60_000;

export type PackPurchaseResumeSummary = {
  selected: number;
  linked: number;
  alreadyCharged: number;
  unconfirmed: number;
  inProgress: number;
  nothing: number;
  conflicts: number;
  errors: number;
};

export async function resumeUnconfirmedPackPurchases(
  admin: AdminClient,
  provider: () => BillingProvider,
  options: { limit?: number; minAgeMs?: number; budgetMs?: number; now?: () => number } = {},
): Promise<PackPurchaseResumeSummary> {
  const limit = options.limit ?? PACK_PURCHASE_RESUME_BATCH;
  const minAgeMs = options.minAgeMs ?? PACK_PURCHASE_RESUME_MIN_AGE_MS;
  const now = options.now ?? Date.now;
  const startedAt = now();
  const nowIso = new Date(startedAt).toISOString();
  const cutoffIso = new Date(startedAt - minAgeMs).toISOString();

  const { data, error } = await admin
    .from("pack_purchases")
    .select("id")
    .eq("status", "pending")
    .is("provider_charge_id", null)
    .not("charge_create_started_at", "is", null)
    .lte("charge_create_started_at", cutoffIso)
    .or(`purchase_locked_until.is.null,purchase_locked_until.lte.${nowIso}`)
    .order("charge_create_started_at", { ascending: true })
    .limit(limit);
  if (error) throw new Error(`pack_purchases: ${error.code ?? error.message}`);

  const summary: PackPurchaseResumeSummary = {
    selected: data?.length ?? 0,
    linked: 0,
    alreadyCharged: 0,
    unconfirmed: 0,
    inProgress: 0,
    nothing: 0,
    conflicts: 0,
    errors: 0,
  };
  const deadline = startedAt + (options.budgetMs ?? 40_000);
  let attempted = 0;
  for (const row of data ?? []) {
    if (attempted > 0 && now() >= deadline) break; // restante fica para a próxima execução
    attempted += 1;
    try {
      const result = await reconcilePackPurchase(admin, provider, row.id);
      switch (result.status) {
        case "linked":
          summary.linked += 1;
          break;
        case "already_charged":
          summary.alreadyCharged += 1;
          break;
        case "unconfirmed":
          summary.unconfirmed += 1;
          break;
        case "in_progress":
          summary.inProgress += 1;
          break;
        case "nothing":
          summary.nothing += 1;
          break;
        case "conflict":
          summary.conflicts += 1;
          break;
        case "retry":
          summary.errors += 1;
          break;
      }
    } catch {
      // reconcilePackPurchase converte as falhas conhecidas em resultado; uma exceção aqui é
      // inesperada. Conta como erro desta compra e segue para a próxima.
      summary.errors += 1;
    }
  }
  return summary;
}
