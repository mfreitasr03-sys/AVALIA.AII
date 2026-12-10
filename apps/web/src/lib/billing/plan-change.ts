import "server-only";
// Troca de plano agendada (C4b-1): upgrade e downgrade no próximo ciclo, sem cobrança proporcional.
//
// requestPlanChange
//   1. lê a assinatura vigente no provedor: cartão → recusado (alterar valor exige tokenização ainda não validada)
//   2. request_plan_change (transacional, mesmo lock da C3): pedido no histórico + pending_plan
//   3. syncPlanChange: novo valor na assinatura e nas cobranças PENDENTES já geradas (updatePendingCharges)
// O novo plano só passa a ser o atual quando o pagamento correspondente é confirmado (apply_payment_event da C3).
// Cobrança já paga nunca é alterada (o provedor só atualiza pendentes; a verificação ignora pagas).
//
// syncPlanChange (repetível com segurança: o PUT de valor é idempotente)
//   reserva com token (claim_plan_change_sync) → PUT → LÊ DE VOLTA assinatura e cobranças pendentes → só registra
//   'done' se o valor-alvo estiver confirmado. Timeout, rede, 5xx ou leitura divergente NUNCA viram sucesso:
//   ficam pendentes para nova tentativa. Recusa 4xx → failed (nova tentativa manual).
//
// revertPlanChange: só enquanto nenhuma cobrança com o novo valor foi paga (conferido no provedor e no banco).

import type { Plan } from "@avalia/shared";
import type { AdminClient } from "@/lib/supabase/admin";
import { BillingError, type BillingCharge, type BillingProvider } from "./types";

export type PlanChangeRefusal =
  | "confirmation_required"
  | "same_plan"
  | "not_active"
  | "cancel_requested"
  | "not_linked"
  | "unsupported_plan"
  | "pending_plan_conflict"
  | "change_pending"
  | "unknown_business"
  | "card_not_supported";

export type SyncResult =
  | { sync: "done" }
  /** Sem confirmação (timeout, rede, 5xx, leitura divergente): pendente, nova tentativa segura. */
  | { sync: "pending"; reason: string }
  /** Recusa definitiva do provedor: nova tentativa só manual (retry_plan_change_sync). */
  | { sync: "failed"; reason: string }
  /** Outra sincronização em andamento. */
  | { sync: "in_progress" }
  /** Quarentena: reversão anterior sem confirmação; nova sincronização só 1 hora após ela (sem efeito financeiro). */
  | { sync: "quarantine" }
  | { sync: "nothing" };

export type RequestPlanChangeResult =
  | ({ status: "scheduled" | "duplicate"; changeId: string } & SyncResult)
  | { status: "refused"; reason: PlanChangeRefusal; changeId?: string }
  | { status: "retry"; reason: string };

export type RevertPlanChangeResult =
  | ({ status: "reverting"; changeId: string } & SyncResult)
  | { status: "refused"; reason: "new_value_paid" | "already_applied" | "not_open" | "in_progress" }
  | { status: "retry"; reason: string };

const PAID: ReadonlySet<BillingCharge["status"]> = new Set(["confirmed", "received"]);
const OPEN: ReadonlySet<BillingCharge["status"]> = new Set(["pending", "overdue"]);

export async function requestPlanChange(
  admin: AdminClient,
  provider: () => BillingProvider,
  input: { businessId: string; plan: Plan; confirmUpgrade: boolean; requestedBy?: string | null },
): Promise<RequestPlanChangeResult> {
  const { data: sub, error } = await admin
    .from("subscriptions")
    .select("provider_subscription_id")
    .eq("business_id", input.businessId)
    .maybeSingle();
  if (error) return { status: "retry", reason: `subscriptions: ${error.code ?? "erro"}` };
  if (!sub?.provider_subscription_id) return { status: "refused", reason: "not_linked" };

  // 1. Forma de pagamento (leitura): cartão bloqueado até a tokenização ser validada no sandbox.
  let billing: BillingProvider;
  try {
    billing = provider();
    const current = await billing.getSubscription(sub.provider_subscription_id);
    if (current.method === "card") return { status: "refused", reason: "card_not_supported" };
  } catch (e) {
    return { status: "retry", reason: `getSubscription: ${technical(e)}` };
  }

  // 2. Pedido (transacional no banco)
  const { data, error: rpcError } = await admin.rpc("request_plan_change", {
    p_business_id: input.businessId,
    p_plan: input.plan,
    p_confirm_upgrade: input.confirmUpgrade,
    p_requested_by: input.requestedBy ?? null,
  });
  if (rpcError) return { status: "retry", reason: `request_plan_change: ${rpcError.code ?? "erro"}` };
  const row = data?.[0];
  if (!row) return { status: "retry", reason: "request_plan_change sem resultado" };
  if (row.status !== "ok" && row.status !== "duplicate") {
    return { status: "refused", reason: row.status, ...(row.change_id ? { changeId: row.change_id } : {}) };
  }

  // 3. Sincronização (repetição do mesmo pedido só sincroniza se ainda não confirmado: sem operações duplicadas)
  const sync = await syncPlanChange(admin, () => billing, row.change_id!);
  return { status: row.status === "ok" ? "scheduled" : "duplicate", changeId: row.change_id!, ...sync };
}

export async function syncPlanChange(admin: AdminClient, provider: () => BillingProvider, changeId: string): Promise<SyncResult> {
  const { data, error } = await admin.rpc("claim_plan_change_sync", { p_change_id: changeId });
  if (error) return { sync: "pending", reason: `claim_plan_change_sync: ${error.code ?? "erro"}` };
  const claim = data?.[0];
  if (!claim || claim.status === "nothing") return { sync: "nothing" };
  if (claim.status === "in_progress") return { sync: "in_progress" };
  if (claim.status === "quarantine") return { sync: "quarantine" };
  const token = claim.sync_token!;
  const subscriptionId = claim.provider_subscription_id!;
  const target = claim.target_cents!;

  // Reversão: uma cobrança do ciclo vigente em diante já paga com o novo valor impede a confirmação (o pagamento ainda vai chegar e o
  // novo plano precisa continuar aceito; o trigger então aplica o plano e agenda a sincronização correta).
  let paidGuard: { newPriceCents: number; fromDate: string } | null = null;

  let outcome: "done" | "uncertain" | "unavailable" | "refused" | "mismatch";
  let detail: string | null = null;
  try {
    if (claim.kind === "revert") {
      paidGuard = await revertGuard(admin, changeId);
      if (!paidGuard) throw new Error("dados da reversão indisponíveis"); // registrado como unavailable; nada enviado
    }
    const billing = provider();
    try {
      await billing.updateSubscription(subscriptionId, { amountCents: target, updatePendingCharges: true });
    } catch (e) {
      if (isDefiniteRefusal(e)) throw e;
      detail = `updateSubscription: ${technical(e)}`; // incerto: confirmar pela leitura antes de qualquer conclusão
    }
    const check = await confirmed(billing, subscriptionId, target, paidGuard);
    outcome = check === "ok" ? "done" : detail ? "uncertain" : "mismatch";
    if (check === "new_value_paid") detail = "cobrança futura com o novo valor já paga; reversão não confirmada";
    else if (outcome === "mismatch") detail = "valor no provedor ainda diferente do alvo após a atualização";
  } catch (e) {
    outcome = isDefiniteRefusal(e) ? "refused" : "unavailable";
    detail = technical(e);
  }

  const { data: recorded, error: finishError } = await admin.rpc("finish_plan_change_sync", {
    p_change_id: changeId,
    p_token: token,
    p_target_cents: target,
    p_outcome: outcome,
    p_error: detail,
  });
  if (finishError) return { sync: "pending", reason: `finish_plan_change_sync: ${finishError.code ?? "erro"}` };
  if (recorded !== "recorded") return { sync: "pending", reason: `resultado não registrado (${String(recorded)})` };
  if (outcome === "done") return { sync: "done" };
  if (outcome === "refused") return { sync: "failed", reason: detail ?? "recusado" };
  return { sync: "pending", reason: detail ?? outcome };
}

export async function revertPlanChange(
  admin: AdminClient,
  provider: () => BillingProvider,
  input: { businessId: string; changeId: string },
): Promise<RevertPlanChangeResult> {
  const { data: change, error } = await admin
    .from("subscription_plan_changes")
    .select("provider_subscription_id, to_price_cents, status")
    .eq("id", input.changeId)
    .eq("business_id", input.businessId)
    .maybeSingle();
  if (error) return { status: "retry", reason: `subscription_plan_changes: ${error.code ?? "erro"}` };
  if (!change || (change.status !== "requested" && change.status !== "synced")) {
    return { status: "refused", reason: change?.status === "applied" ? "already_applied" : "not_open" };
  }

  // Cobrança do ciclo vigente em diante já paga com o novo valor no provedor (mesmo que o evento ainda não tenha
  // chegado): não reverte. Mesma janela da confirmação (revertGuard): pagamentos históricos não bloqueiam.
  let billing: BillingProvider;
  try {
    const guard = await revertGuard(admin, input.changeId);
    if (!guard) return { status: "retry", reason: "dados da reversão indisponíveis" };
    billing = provider();
    const charges = await billing.listSubscriptionCharges(change.provider_subscription_id);
    if (charges.some((c) => !c.deleted && PAID.has(c.status) && c.amountCents === guard.newPriceCents && c.dueDate >= guard.fromDate)) {
      return { status: "refused", reason: "new_value_paid" };
    }
  } catch (e) {
    return { status: "retry", reason: `listSubscriptionCharges: ${technical(e)}` };
  }

  const { data: res, error: rpcError } = await admin.rpc("revert_plan_change", {
    p_business_id: input.businessId,
    p_change_id: input.changeId,
  });
  if (rpcError) return { status: "retry", reason: `revert_plan_change: ${rpcError.code ?? "erro"}` };
  if (res !== "ok") return { status: "refused", reason: res as Exclude<typeof res, "ok"> };
  const sync = await syncPlanChange(admin, () => billing, input.changeId);
  return { status: "reverting", changeId: input.changeId, ...sync };
}

/** Confirmação por leitura: valor da assinatura e de todas as cobranças pendentes/vencidas = alvo (pagas ignoradas). */
async function confirmed(
  billing: BillingProvider,
  subscriptionId: string,
  target: number,
  paidGuard: { newPriceCents: number; fromDate: string } | null,
): Promise<"ok" | "different" | "new_value_paid"> {
  const subscription = await billing.getSubscription(subscriptionId);
  if (subscription.amountCents !== target) return "different";
  const charges = await billing.listSubscriptionCharges(subscriptionId);
  if (
    paidGuard &&
    charges.some((c) => !c.deleted && PAID.has(c.status) && c.amountCents === paidGuard.newPriceCents && c.dueDate >= paidGuard.fromDate)
  ) {
    return "new_value_paid";
  }
  return charges.filter((c) => !c.deleted && OPEN.has(c.status)).every((c) => c.amountCents === target) ? "ok" : "different";
}

/**
 * Novo preço do pedido e início do CICLO VIGENTE (data SP de current_period_start): cobranças pagas com o novo
 * valor a partir daí (ciclo vigente, vencidas e futuras) impedem a confirmação; pagamentos históricos, de ciclos
 * anteriores (ex.: quando o cliente já esteve no outro plano), não.
 */
async function revertGuard(admin: AdminClient, changeId: string): Promise<{ newPriceCents: number; fromDate: string } | null> {
  const { data: change } = await admin.from("subscription_plan_changes").select("business_id, to_price_cents").eq("id", changeId).maybeSingle();
  if (!change) return null;
  const { data: sub } = await admin.from("subscriptions").select("current_period_start").eq("business_id", change.business_id).maybeSingle();
  if (!sub?.current_period_start) return null;
  return { newPriceCents: change.to_price_cents, fromDate: SP_DATE.format(new Date(sub.current_period_start)) };
}
const SP_DATE = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo", year: "numeric", month: "2-digit", day: "2-digit" });

/** Só HTTP 400 com erros de validação do provedor e 401/403 comprovam que nada mudou (mesmo critério da C4a). */
function isDefiniteRefusal(e: unknown): e is BillingError {
  if (!(e instanceof BillingError)) return false;
  if (e.kind === "auth") return e.httpStatus === 401 || e.httpStatus === 403;
  return e.kind === "rejected" && e.httpStatus === 400 && e.codes.length > 0;
}

function technical(e: unknown): string {
  if (e instanceof BillingError) return `${e.kind}${e.httpStatus ? ` (HTTP ${e.httpStatus})` : ""}`;
  if (e instanceof Error && e.name === "MissingConfigError") return e.message;
  return "erro interno";
}

