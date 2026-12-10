import "server-only";

// Efetivação do cancelamento no provedor (C4b-3, E8) — a C4b-2 deixou o contrato do provedor
// (updateSubscription/endDate, deleteCharge/restoreCharge, cancelSubscription) sem chamadores;
// este é o serviço que o liga. A efetivação é feita por um job (/api/jobs/cancel-effectuate,
// a cada 5 min, mesmo padrão da C4b-1) sobre a reserva de claim_cancel_effectuation — nunca
// por chamada direta ao provedor fora da reserva (fencing).
//
// Direções (decididas no claim; o SQL re-checa o estado no finish):
//   effectuate — pedido pendente sem confirmação: PUT endDate = cancel_at − 1 dia (o último
//     dia do ciclo pago), remover as cobranças futuras (vencimento >= cancel_at, pendentes/
//     vencidas; pagas o provedor recusa com 400 — H6 — e não são removidas) e confirmar por
//     leitura (o fim precisa ser < cancel_at). Só então o flag é gravado e o lifecycle pode
//     finalizar. Ciclo pago já encerrado (cancel_at passado) ou assinatura já cancelada
//     localmente (M-1 da auditoria E7: a tolerância cancelou com pedido pendente e provedor
//     não confirmado — nesse caminho nenhuma op 'finalize' é gravada) → DELETE da assinatura
//     (o PUT de um endDate passado não é o caminho; o DELETE remove as pendentes junto — E6
//     T9a/T6b). Assinatura já encerrada/removida no provedor (GET 404, deleted, inactive ou
//     expired) → 'done': a recorrência já parou; o PUT é pulado (não faz sentido reativar o
//     fim de uma assinatura encerrada). As cobranças futuras ainda são removidas nesse caso —
//     D13: EXPIRED no lote não significa cobrança pendente removida.
//   cleanup — pedido revertido com o flag setado: limpar o endDate (PUT null — H3: limpa o
//     fim e retoma a geração) e restaurar as cobranças removidas pela efetivação (as do detail
//     da última op 'done'; uma já restaurada é pulada como já presente), confirmando por
//     leitura (fim null). Provedor sem a assinatura (404/deleted) → 'mismatch' com o flag
//     mantido (throttle de 24 h na seleção; recuperação manual).
//
// O PUT é idempotente e a confirmação é por leitura, no padrão da C4b-1: timeout, rede, 5xx
// ou leitura divergente NUNCA viram sucesso — ficam pendentes para nova tentativa. A diferença
// para o plan-change é o vocabulário: aqui não há recusa definitiva ('refused') — um 400, um
// 401/403 ou um conflito vira 'mismatch' (nova tentativa depois): depois dos pré-cheques, um
// 400 é estado transitório do provedor e a nova tentativa converge pela leitura. O finish só
// grava o flag com outcome 'done'; qualquer outro outcome só registra a op.
// A remoção de futuras usa a listagem (só as vivas interessam — D1) e o registro das removidas
// vai no detail da op (GET por id e PAYMENT_DELETED continuam sendo as fontes para removida).
// A listagem nunca é usada como prova de remoção — a confirmação é o endDate lido.
// O DELETE remove as pendentes/vencidas sozinho (E6 T9a/T9b/T6b: paga preservada) — sem
// remoção separada de cobranças nesse caminho. Um 400 por cobrança (virou paga entre a
// listagem e o DELETE) é tolerado e registrado como 'skipped' (invalid_action).

import type { AdminClient } from "@/lib/supabase/admin";
import { BillingError, type BillingProvider } from "./types";

export type EffectuateDirection = "effectuate" | "cleanup";

export type EffectuateResult =
  | { effectuate: "done"; direction: EffectuateDirection; detail: Record<string, unknown> }
  | { effectuate: "pending"; reason: string }
  | { effectuate: "nothing" }
  | { effectuate: "in_progress" };

export type CancelEffectuateSummary = {
  selected: number;
  done: number;
  pending: number;
  nothing: number;
  inProgress: number;
  errors: number;
};

export const CANCEL_EFFECTUATE_BATCH = 10;
export const CANCEL_EFFECTUATE_MIN_AGE_MS = 5 * 60_000;
export const CANCEL_EFFECTUATE_MISMATCH_THROTTLE_MS = 24 * 60 * 60_000;
export const CANCEL_EFFECTUATE_BUDGET_MS = 40_000;

const SP_DATE = new Intl.DateTimeFormat("en-CA", {
  timeZone: "America/Sao_Paulo",
  year: "numeric",
  month: "2-digit",
  day: "2-digit",
});

/** Data civil de hoje em America/Sao_Paulo (YYYY-MM-DD). */
export function spToday(): string {
  return SP_DATE.format(new Date());
}

/** Data civil YYYY-MM-DD ± dias (aritmética em UTC, sem fuso). */
export function addDays(date: string, days: number): string {
  const d = new Date(`${date}T12:00:00Z`);
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().slice(0, 10);
}

type EffectuateOutcome = "done" | "uncertain" | "unavailable" | "mismatch";

type DirectionOutcome = {
  outcome: EffectuateOutcome;
  detail: Record<string, unknown>;
  error?: string;
};

type DeletedCharge = { id: string; due_date: string };

function technical(e: unknown): string {
  if (e instanceof BillingError) return `${e.kind}${e.httpStatus ? ` (HTTP ${e.httpStatus})` : ""}`;
  if (e instanceof Error && e.name === "MissingConfigError") return e.message;
  return "erro interno";
}

/** Classificação de erro do provedor para outcome da op (mesmo mapa da C4b-1, sem 'refused'). */
function classifyOutcome(e: unknown): EffectuateOutcome {
  if (e instanceof BillingError) {
    if (e.kind === "uncertain") return "uncertain";
    if (e.kind === "unavailable" || e.kind === "rate_limited") return "unavailable";
    return "mismatch"; // rejected/auth/conflict/config: registrado, nova tentativa depois
  }
  return "unavailable";
}

function isNotFound(e: unknown): boolean {
  return e instanceof BillingError && e.kind === "not_found";
}

type ClaimRow = {
  status: "ok" | "nothing" | "in_progress";
  direction: EffectuateDirection | null;
  provider_subscription_id: string | null;
  cancel_at: string | null;
  subscription_status: string | null;
  token: string | null;
  detail: unknown;
};

/** Efetiva (ou limpa) o cancelamento de um negócio no provedor, sob reserva. */
export async function effectuateCancellation(
  admin: AdminClient,
  provider: () => BillingProvider,
  businessId: string,
): Promise<EffectuateResult> {
  let claimData: ClaimRow[] | null;
  try {
    const { data, error } = await admin.rpc("claim_cancel_effectuation", {
      p_business_id: businessId,
    });
    if (error) {
      return { effectuate: "pending", reason: `claim_cancel_effectuation: ${error.code ?? "erro"}` };
    }
    claimData = data as ClaimRow[] | null;
  } catch {
    return { effectuate: "pending", reason: "claim_cancel_effectuation: erro" };
  }
  const claim = claimData?.[0];
  if (!claim || claim.status === "nothing") return { effectuate: "nothing" };
  if (claim.status === "in_progress") return { effectuate: "in_progress" };
  const token = claim.token;
  const subscriptionId = claim.provider_subscription_id;
  const direction = claim.direction;
  if (!token || !subscriptionId || !direction) {
    return { effectuate: "pending", reason: "claim sem token, assinatura ou direção" };
  }
  const cancelAt = claim.cancel_at;
  if (direction === "effectuate" && !cancelAt) {
    return { effectuate: "pending", reason: "claim effectuate sem cancel_at" };
  }

  let result: DirectionOutcome;
  try {
    const billing = provider();
    result =
      direction === "effectuate"
        ? await effectuate(billing, subscriptionId, cancelAt as string, claim.subscription_status)
        : await cleanup(billing, subscriptionId, claim.detail);
  } catch (e) {
    result = { outcome: classifyOutcome(e), detail: { direction }, error: technical(e) };
  }

  let recorded: unknown;
  try {
    const { data, error: finishError } = await admin.rpc("finish_cancel_effectuation", {
      p_business_id: businessId,
      p_token: token,
      p_direction: direction,
      p_outcome: result.outcome,
      p_error: result.error ?? null,
      p_detail: result.detail,
    });
    if (finishError) {
      return { effectuate: "pending", reason: `finish_cancel_effectuation: ${finishError.code ?? "erro"}` };
    }
    recorded = data;
  } catch {
    return { effectuate: "pending", reason: "finish_cancel_effectuation: erro" };
  }
  if (recorded !== "recorded") {
    return { effectuate: "pending", reason: `resultado não registrado (${String(recorded)})` };
  }
  if (result.outcome === "done") {
    return { effectuate: "done", direction, detail: result.detail };
  }
  return { effectuate: "pending", reason: result.error ?? result.outcome };
}

/** Direção effectuate: parar a recorrência no provedor (PUT endDate ou DELETE) e remover as futuras. */
async function effectuate(
  billing: BillingProvider,
  subscriptionId: string,
  cancelAt: string,
  localStatus: string | null,
): Promise<DirectionOutcome> {
  const targetEndDate = addDays(cancelAt, -1);
  const today = spToday();
  const detail: Record<string, unknown> = { direction: "effectuate" };

  // Estado atual no provedor (leitura): sem ele não se decide PUT vs DELETE vs já encerrado.
  let current;
  try {
    current = await billing.getSubscription(subscriptionId);
  } catch (e) {
    if (isNotFound(e)) return { outcome: "done", detail: { ...detail, provider_deleted: true } };
    throw e;
  }
  if (current.deleted) return { outcome: "done", detail: { ...detail, provider_deleted: true } };

  const stopped = current.status !== "active";
  if (!stopped) {
    // Ciclo pago já encerrado (ou assinatura já cancelada localmente — M-1): parar agora (DELETE).
    if (localStatus === "canceled" || targetEndDate < today) {
      return await deleteNow(billing, subscriptionId);
    }
    // Fim já correto (ou anterior ao alvo): nada a mudar no fim — as futuras ainda são removidas.
    if (current.endDate !== null && current.endDate < cancelAt) {
      detail.provider_end_date = current.endDate;
      detail.end_date_already_set = true;
    } else {
      const updated = await billing.updateSubscription(subscriptionId, { endDate: targetEndDate });
      detail.provider_end_date = updated.endDate;
    }
  } else {
    detail.provider_status = current.status;
    detail.provider_end_date = current.endDate;
  }

  // Remover cobranças futuras (vencimento >= cancel_at, pendentes/vencidas; pagas → 400, não
  // remover). O PUT preserva as pendentes, então a remoção roda em todos os caminhos — inclusive
  // com a assinatura já encerrada (D13: EXPIRED no lote não prova que não há pendente).
  const { deleted, skipped } = await deleteFutureCharges(billing, subscriptionId, cancelAt);
  detail.deleted = deleted;
  detail.skipped = skipped;

  // Confirmar por leitura: o fim precisa ser < cancel_at (ou a assinatura precisa não estar ativa).
  let check;
  try {
    check = await billing.getSubscription(subscriptionId);
  } catch (e) {
    if (isNotFound(e)) return { outcome: "done", detail: { ...detail, provider_deleted: true } };
    throw e;
  }
  if (check.deleted) return { outcome: "done", detail: { ...detail, provider_deleted: true } };
  if (check.status === "active" && (check.endDate === null || check.endDate >= cancelAt)) {
    return {
      outcome: "mismatch",
      detail,
      error: "endDate no provedor diferente do alvo após a atualização",
    };
  }
  return { outcome: "done", detail };
}

/** Parada imediata (DELETE): ciclo pago já encerrado ou assinatura já cancelada localmente (M-1). */
async function deleteNow(billing: BillingProvider, subscriptionId: string): Promise<DirectionOutcome> {
  const detail: Record<string, unknown> = { direction: "effectuate", method: "delete" };
  try {
    await billing.cancelSubscription(subscriptionId);
  } catch (e) {
    if (isNotFound(e)) return { outcome: "done", detail: { ...detail, provider_deleted: true } };
    throw e;
  }
  let check;
  try {
    check = await billing.getSubscription(subscriptionId);
  } catch (e) {
    if (isNotFound(e)) return { outcome: "done", detail: { ...detail, provider_deleted: true } };
    throw e;
  }
  if (check.deleted || check.status !== "active") {
    return { outcome: "done", detail: { ...detail, provider_status: check.status } };
  }
  return {
    outcome: "mismatch",
    detail,
    error: "assinatura ainda ativa no provedor após o DELETE",
  };
}

/** Remove as cobranças futuras da assinatura (vencimento >= cancel_at, pendentes/vencidas). */
async function deleteFutureCharges(
  billing: BillingProvider,
  subscriptionId: string,
  cancelAt: string,
): Promise<{ deleted: DeletedCharge[]; skipped: { id: string; reason: string }[] }> {
  const charges = await billing.listSubscriptionCharges(subscriptionId);
  const deleted: DeletedCharge[] = [];
  const skipped: { id: string; reason: string }[] = [];
  for (const c of charges) {
    if (c.deleted || c.dueDate < cancelAt) continue;
    if (c.status !== "pending" && c.status !== "overdue") continue;
    try {
      await billing.deleteCharge(c.id);
      deleted.push({ id: c.id, due_date: c.dueDate });
    } catch (e) {
      // Virou paga entre a listagem e o DELETE (H6): não é erro — registra e segue.
      if (e instanceof BillingError && e.kind === "rejected" && e.httpStatus === 400) {
        skipped.push({ id: c.id, reason: "invalid_action" });
        continue;
      }
      throw e;
    }
  }
  return { deleted, skipped };
}

/** Direção cleanup: limpar o endDate e restaurar as cobranças removidas pela efetivação. */
async function cleanup(
  billing: BillingProvider,
  subscriptionId: string,
  effectuateDetail: unknown,
): Promise<DirectionOutcome> {
  const detail: Record<string, unknown> = { direction: "cleanup" };
  let current;
  try {
    current = await billing.getSubscription(subscriptionId);
  } catch (e) {
    if (isNotFound(e)) {
      return {
        outcome: "mismatch",
        detail: { ...detail, provider_deleted: true },
        error: "assinatura não encontrada no provedor",
      };
    }
    throw e;
  }
  if (current.deleted) {
    return {
      outcome: "mismatch",
      detail: { ...detail, provider_deleted: true },
      error: "assinatura removida no provedor",
    };
  }

  // 1. Limpar o endDate (H3: PUT null limpa o fim e retoma a geração). Pular se já nulo.
  let endDateCleared = false;
  if (current.endDate !== null) {
    await billing.updateSubscription(subscriptionId, { endDate: null });
    endDateCleared = true;
  } else {
    endDateCleared = true;
  }
  detail.end_date_cleared = endDateCleared;

  // 2. Restaurar as cobranças removidas pela efetivação (só as do detail). Uma já restaurada é
  // pulada como já presente — o objetivo é a cobrança existir, não o restore em si.
  const toRestore = parseDeletedCharges(effectuateDetail);
  if (toRestore === null) detail.detail_note = "detail da efetivação ausente ou inválido";
  const restored: string[] = [];
  const skipped: { id: string; reason: string }[] = [];
  for (const { id } of toRestore ?? []) {
    const r = await restoreChargeIfDeleted(billing, id);
    if (r.ok) restored.push(id);
    else skipped.push({ id, reason: r.reason });
  }
  detail.restored = restored;
  detail.skipped = skipped;
  if (skipped.length > 0) {
    return {
      outcome: "mismatch",
      detail,
      error: "nem todas as cobranças removidas puderam ser restauradas",
    };
  }

  // 3. Confirmar por leitura: fim limpo.
  const check = await billing.getSubscription(subscriptionId);
  if (check.deleted) {
    return {
      outcome: "mismatch",
      detail,
      error: "assinatura removida no provedor durante a limpeza",
    };
  }
  if (check.endDate !== null) {
    return {
      outcome: "mismatch",
      detail,
      error: "endDate no provedor diferente de null após a limpeza",
    };
  }
  return { outcome: "done", detail };
}

/** As cobranças removidas pela efetivação, do detail da op (null = detail ausente/inválido). */
function parseDeletedCharges(detail: unknown): DeletedCharge[] | null {
  if (typeof detail !== "object" || detail === null) return null;
  const deleted = (detail as { deleted?: unknown }).deleted;
  if (!Array.isArray(deleted)) return null;
  const out: DeletedCharge[] = [];
  for (const item of deleted) {
    if (typeof item === "object" && item !== null && typeof (item as { id?: unknown }).id === "string") {
      out.push({ id: (item as { id: string }).id, due_date: String((item as { due_date?: unknown }).due_date ?? "") });
    }
  }
  return out;
}

/** Restaura a cobrança se ela estiver removida; ok=true significa "a cobrança existe". */
async function restoreChargeIfDeleted(
  billing: BillingProvider,
  chargeId: string,
): Promise<{ ok: boolean; reason: string }> {
  const charge = await billing.getCharge(chargeId);
  if (!charge.deleted) return { ok: true, reason: "already_present" };
  try {
    const restored = await billing.restoreCharge(chargeId);
    return restored.deleted
      ? { ok: false, reason: "still_deleted" }
      : { ok: true, reason: "restored" };
  } catch (e) {
    if (e instanceof BillingError && e.kind === "rejected" && e.httpStatus === 400) {
      // Pode já ter sido restaurada entre a leitura e o restore: conferir.
      const again = await billing.getCharge(chargeId);
      return again.deleted
        ? { ok: false, reason: "restore_refused" }
        : { ok: true, reason: "already_present" };
    }
    throw e;
  }
}

export type ResumeCancelEffectuationsOptions = {
  limit?: number;
  minAgeMs?: number;
  mismatchThrottleMs?: number;
  budgetMs?: number;
  now?: () => number;
};

/**
 * Retoma as efetivações pendentes: pedido pendente sem confirmação (effectuate) ou pedido
 * revertido com o flag setado (cleanup), status active/past_due/canceled — incluir 'canceled'
 * é o M-1 da auditoria E7. Seleção por updated_at (idade mínima 5 min, para não disputar com
 * pedido/reversão/efetivação em curso), teto de 10 por execução, orçamento de 40 s. Negócios
 * com 'mismatch' recente (24 h) são pulados — o ruído de um negócio travado fica limitado a
 * 1 op/dia e a auto-cura diária é tentada. O provedor é instanciado uma vez antes do loop:
 * falha de configuração vira erro da rota (500), sem ops escritas.
 */
export async function resumePendingCancelEffectuations(
  admin: AdminClient,
  provider: () => BillingProvider,
  options: ResumeCancelEffectuationsOptions = {},
): Promise<CancelEffectuateSummary> {
  const limit = options.limit ?? CANCEL_EFFECTUATE_BATCH;
  const minAgeMs = options.minAgeMs ?? CANCEL_EFFECTUATE_MIN_AGE_MS;
  const mismatchThrottleMs = options.mismatchThrottleMs ?? CANCEL_EFFECTUATE_MISMATCH_THROTTLE_MS;
  const budgetMs = options.budgetMs ?? CANCEL_EFFECTUATE_BUDGET_MS;
  const now = options.now ?? Date.now;
  const startedAt = now();
  const cutoffIso = new Date(startedAt - minAgeMs).toISOString();
  const throttleIso = new Date(startedAt - mismatchThrottleMs).toISOString();

  const billing = provider(); // fail fast se o provedor não estiver configurado
  const statuses = ["active", "past_due", "canceled"] as const;
  const { data: effectuateRows, error: effError } = await admin
    .from("subscriptions")
    .select("business_id, updated_at")
    .not("cancel_requested_at", "is", null)
    .is("cancel_provider_confirmed_at", null)
    .in("status", statuses)
    .lte("updated_at", cutoffIso)
    .order("updated_at", { ascending: true })
    .limit(limit);
  if (effError) throw new Error(`seleção effectuate: ${effError.code ?? "erro"}`);
  const { data: cleanupRows, error: clnError } = await admin
    .from("subscriptions")
    .select("business_id, updated_at")
    .is("cancel_requested_at", null)
    .not("cancel_provider_confirmed_at", "is", null)
    .in("status", statuses)
    .lte("updated_at", cutoffIso)
    .order("updated_at", { ascending: true })
    .limit(limit);
  if (clnError) throw new Error(`seleção cleanup: ${clnError.code ?? "erro"}`);
  const candidates = [...(effectuateRows ?? []), ...(cleanupRows ?? [])]
    .sort((a, b) => String(a.updated_at).localeCompare(String(b.updated_at)))
    .map((r) => r.business_id as string);
  const unique = [...new Set(candidates)];

  let throttled = new Set<string>();
  if (unique.length > 0) {
    const { data: ops, error: opsError } = await admin
      .from("subscription_cancellation_ops")
      .select("business_id")
      .eq("kind", "effectuate")
      .eq("outcome", "mismatch")
      .in("business_id", unique)
      .gte("created_at", throttleIso);
    if (opsError) throw new Error(`seleção de throttle: ${opsError.code ?? "erro"}`);
    throttled = new Set((ops ?? []).map((o) => o.business_id as string));
  }
  const selected = unique.filter((id) => !throttled.has(id)).slice(0, limit);

  const summary: CancelEffectuateSummary = {
    selected: selected.length,
    done: 0,
    pending: 0,
    nothing: 0,
    inProgress: 0,
    errors: 0,
  };
  const deadline = startedAt + budgetMs;
  let attempted = 0;
  for (const businessId of selected) {
    if (attempted > 0 && now() >= deadline) break;
    attempted += 1;
    try {
      const result = await effectuateCancellation(admin, () => billing, businessId);
      switch (result.effectuate) {
        case "done":
          summary.done += 1;
          break;
        case "pending":
          summary.pending += 1;
          break;
        case "nothing":
          summary.nothing += 1;
          break;
        case "in_progress":
          summary.inProgress += 1;
          break;
      }
    } catch {
      summary.errors += 1;
    }
  }
  return summary;
}
