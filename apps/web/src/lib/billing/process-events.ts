import "server-only";
// Processador da fila de eventos financeiros (C3c). O webhook processa só o evento recebido
// (processBillingEvent); a retomada de pendentes é do job de recuperação (C3d, processPendingBillingEvents). Trabalha só com os metadados gravados (nunca com o corpo bruto),
// então qualquer evento pendente pode ser retomado.
//
// Para cada evento reservado (claim_billing_events, com lock_token):
//   reconcile / dispute      → finish com reconcile_<motivo>  (sem efeito em créditos)
//   financial                → resolve negócio, tipo, plano e ciclo → apply_payment_event → finish(resultado)
//   assinatura anterior (C4f) → o negócio vem do histórico (billing_subscriptions); o banco aplica só os
//                              efeitos permitidos sobre o pagamento daquela assinatura (a vigente não é
//                              tocada) e conclui pagamentos desconhecidos em conciliação
//   dados incoerentes        → finish com rejected_<motivo>   (fica na view de conciliação)
//   sem vínculo ainda        → fail (pendente): o vínculo pode ser gravado logo depois (C4); esgotadas as
//                              tentativas, o evento fica destacado como "exhausted" na view
//   falha temporária         → fail (continua pendente; nova tentativa até o limite)

import type { AdminClient } from "@/lib/supabase/admin";
import type { Database } from "@/types/database";
import { BillingError, type BillingProvider } from "./types";
import {
  businessFromPackReference,
  packForAmount,
  parseEventMetadata,
  planForSubscriptionAmount,
  saoPauloLocalToIso,
  type AsaasEventMetadata,
} from "./asaas-webhook";

type EventRow = Database["public"]["Tables"]["webhook_events"]["Row"];
type ApplyArgs = Database["public"]["Functions"]["apply_payment_event"]["Args"];

export const BILLING_PROVIDER = "asaas";

export type ProcessSummary = { claimed: number; finished: number; failed: number; lost: number };

/** Decisão para um evento: concluir com um resultado, ou falha recuperável (fica pendente). */
type Outcome = { finish: string; reason?: string } | { fail: string };

/** Falha temporária: não conclui o evento (nova tentativa depois). Mensagem só técnica. */
class RetryLater extends Error {}

export async function processPendingBillingEvents(
  admin: AdminClient,
  provider: () => BillingProvider,
  options: { limit?: number } = {},
): Promise<ProcessSummary> {
  const { data, error } = await admin.rpc("claim_billing_events", {
    p_limit: options.limit ?? 10,
    p_provider: BILLING_PROVIDER,
  });
  if (error) throw new Error(`claim_billing_events: ${error.code ?? error.message}`);
  return processClaimed(admin, provider, data ?? []);
}

/**
 * Processa só um evento (o que o webhook acabou de gravar). Não reserva nada se ele já foi concluído,
 * está reservado, esgotou as tentativas ou há evento anterior pendente do mesmo pagamento: nesses casos
 * a retomada fica com o job de recuperação (processPendingBillingEvents, em ordem de chegada).
 */
export async function processBillingEvent(
  admin: AdminClient,
  provider: () => BillingProvider,
  externalId: string,
): Promise<ProcessSummary> {
  const { data, error } = await admin.rpc("claim_billing_event", {
    p_provider: BILLING_PROVIDER,
    p_external_id: externalId,
  });
  if (error) throw new Error(`claim_billing_event: ${error.code ?? error.message}`);
  return processClaimed(admin, provider, data ?? []);
}

async function processClaimed(admin: AdminClient, provider: () => BillingProvider, events: EventRow[]): Promise<ProcessSummary> {
  const summary: ProcessSummary = { claimed: events.length, finished: 0, failed: 0, lost: 0 };

  // Em ordem de chegada (claim já ordena): eventos do mesmo pagamento são aplicados na sequência recebida.
  for (const event of events) {
    const outcome = await decide(admin, provider, event).catch((e: unknown): Outcome => ({ fail: technicalMessage(e) }));
    const token = event.lock_token;
    if (!token) {
      summary.lost += 1; // não acontece com claim_billing_events; defensivo
      continue;
    }
    if ("finish" in outcome) {
      const { data: done, error: finishError } = await admin.rpc("finish_billing_event", {
        p_id: event.id,
        p_lock_token: token,
        p_result: outcome.finish,
        p_reconcile_reason: outcome.reason ?? null,
      });
      if (finishError) {
        console.error("[billing.events.finish]", event.id, finishError.code ?? finishError.message);
        summary.failed += 1;
      } else if (done) summary.finished += 1;
      else summary.lost += 1; // reserva tomada por outro processador (fencing): nada é sobrescrito
    } else {
      const { data: released, error: failError } = await admin.rpc("fail_billing_event", {
        p_id: event.id,
        p_lock_token: token,
        p_error: outcome.fail,
      });
      if (failError) console.error("[billing.events.fail]", event.id, failError.code ?? failError.message);
      if (released) summary.failed += 1;
      else summary.lost += 1;
    }
  }
  return summary;
}

async function decide(admin: AdminClient, provider: () => BillingProvider, event: EventRow): Promise<Outcome> {
  const meta = parseEventMetadata(event.payload);
  if (!meta) return { finish: "rejected_invalid_metadata" };
  if (meta.kind === "reconcile" || meta.kind === "dispute") {
    return { finish: `reconcile_${meta.reason ?? "unspecified"}` };
  }
  if (!meta.action) return { finish: "rejected_invalid_metadata" };

  const target = await resolveTarget(admin, meta);
  if ("rejected" in target) return { finish: target.rejected };
  if ("unlinked" in target) return { fail: target.unlinked };

  let cycle: { due: string; next: string } | null = null;
  if (target.kind === "subscription") {
    if (target.historical) {
      // C4f: nunca consulta o provedor pela assinatura anterior (pode nem existir mais lá).
      // Pagamento já registrado → o ciclo gravado (o banco o ignora no ramo histórico; serve de
      // conferência). Pagamento desconhecido → sem ciclo: o banco conclui em conciliação.
      const recorded = await recordedCycle(admin, meta);
      if (recorded && "fail" in recorded) return recorded;
      cycle = recorded;
    } else {
      const resolved = await resolveCycle(admin, provider, meta);
      if ("fail" in resolved) return resolved;
      cycle = resolved;
    }
  }

  const args: ApplyArgs = {
    p_provider: BILLING_PROVIDER,
    p_event: meta.action,
    p_provider_payment_id: meta.payment_id,
    p_business_id: target.businessId,
    p_kind: target.kind,
    p_plan: target.plan,
    p_amount_cents: meta.amount_cents,
    p_credits: target.kind === "pack" ? target.credits : null,
    p_due_date: cycle?.due ?? null,
    p_next_due_date: cycle?.next ?? null,
    p_provider_subscription_id: target.kind === "subscription" ? meta.subscription_id : null,
    // Hora local do Asaas sem fuso: conversão explícita para America/Sao_Paulo (inválida → null = agora).
    p_occurred_at: saoPauloLocalToIso(meta.occurred_at),
  };
  const { data: result, error } = await admin.rpc("apply_payment_event", args);
  if (error) throw new RetryLater(`apply_payment_event falhou (${error.code ?? "sem código"})`);
  if (typeof result !== "string") throw new RetryLater("apply_payment_event sem resultado");
  return { finish: result };
}

type Target =
  | {
      kind: "subscription";
      businessId: string;
      plan: NonNullable<ReturnType<typeof planForSubscriptionAmount>>;
      /** C4f: a assinatura do evento não é a vigente; o negócio veio do histórico. */
      historical: boolean;
    }
  | { kind: "pack"; businessId: string; plan: NonNullable<ReturnType<typeof planForSubscriptionAmount>>; credits: number }
  | { rejected: string }
  | { unlinked: string };

/** Negócio, tipo e plano. Sem vínculo seguro → rejected_* (vai para conciliação, sem crédito). */
async function resolveTarget(admin: AdminClient, meta: AsaasEventMetadata): Promise<Target> {
  if (meta.subscription_id) {
    const plan = planForSubscriptionAmount(meta.amount_cents);
    if (!plan) return { rejected: "rejected_unknown_amount" };
    const { data, error } = await admin
      .from("subscriptions")
      .select("business_id, provider_customer_id")
      .eq("provider_subscription_id", meta.subscription_id)
      .maybeSingle();
    if (error) throw new RetryLater(`subscriptions: ${error.code ?? "erro"}`);
    if (data) {
      if (data.provider_customer_id && data.provider_customer_id !== meta.customer_id) return { rejected: "rejected_customer_mismatch" };
      return { kind: "subscription", businessId: data.business_id, plan, historical: false };
    }
    // C4f: assinatura substituída/encerrada — o histórico (billing_subscriptions, único por
    // provedor + id da assinatura) identifica o negócio dono dela.
    const { data: history, error: historyError } = await admin
      .from("billing_subscriptions")
      .select("business_id, provider_customer_id")
      .eq("provider", BILLING_PROVIDER)
      .eq("provider_subscription_id", meta.subscription_id)
      .maybeSingle();
    if (historyError) throw new RetryLater(`billing_subscriptions: ${historyError.code ?? "erro"}`);
    if (!history) return { unlinked: "assinatura sem vínculo com negócio (provider_subscription_id)" };
    if (history.provider_customer_id && history.provider_customer_id !== meta.customer_id) return { rejected: "rejected_customer_mismatch" };
    return { kind: "subscription", businessId: history.business_id, plan, historical: true };
  }

  const pack = packForAmount(meta.amount_cents);
  if (!pack) return { rejected: "rejected_unknown_amount" };
  const businessId = businessFromPackReference(meta.external_reference);
  if (!businessId) return { unlinked: "cobrança avulsa sem referência de pacote reconhecida" };
  const { data, error } = await admin
    .from("subscriptions")
    .select("business_id, provider_customer_id")
    .eq("business_id", businessId)
    .maybeSingle();
  if (error) throw new RetryLater(`subscriptions: ${error.code ?? "erro"}`);
  if (!data) return { unlinked: "referência de pacote sem negócio correspondente" };
  if (data.provider_customer_id && data.provider_customer_id !== meta.customer_id) return { rejected: "rejected_customer_mismatch" };
  return { kind: "pack", businessId, plan: pack.plan, credits: pack.credits };
}

/** Data civil (YYYY-MM-DD) de um instante em America/Sao_Paulo. */
const SP_DATE = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo", year: "numeric", month: "2-digit", day: "2-digit" });
export function saoPauloDate(instant: string | Date): string {
  return SP_DATE.format(typeof instant === "string" ? new Date(instant) : instant);
}

/** Ciclo gravado em payments, se o pagamento já existe; null se ele ainda não foi registrado. */
async function recordedCycle(
  admin: AdminClient,
  meta: AsaasEventMetadata,
): Promise<{ due: string; next: string } | null | { fail: string }> {
  const { data: existing, error } = await admin
    .from("payments")
    .select("period_start, period_end")
    .eq("provider", BILLING_PROVIDER)
    .eq("provider_payment_id", meta.payment_id)
    .maybeSingle();
  if (error) return { fail: `payments: ${error.code ?? "erro"}` };
  if (existing?.period_start && existing.period_end) {
    return { due: saoPauloDate(existing.period_start), next: saoPauloDate(existing.period_end) };
  }
  return null;
}

/**
 * Ciclo pelas datas reais.
 * - Pagamento JÁ REGISTRADO: usa o ciclo gravado em payments (period_start/period_end, meia-noite de
 *   America/Sao_Paulo) — nunca redetermina pelo Asaas. Assim estorno, vencido e removido são aplicados mesmo
 *   se a assinatura foi removida ou a listagem não devolve mais a próxima cobrança (ou responde 404).
 * - Pagamento NOVO: início = vencimento original (ou atual) desta cobrança; fim = vencimento da próxima
 *   cobrança já gerada da assinatura. Sem a próxima, o evento fica pendente (nunca presume data).
 */
async function resolveCycle(
  admin: AdminClient,
  provider: () => BillingProvider,
  meta: AsaasEventMetadata,
): Promise<{ due: string; next: string } | { fail: string }> {
  const recorded = await recordedCycle(admin, meta);
  if (recorded) return recorded;

  const due = meta.original_due_date ?? meta.due_date;
  let charges;
  try {
    charges = await provider().listSubscriptionCharges(meta.subscription_id!);
  } catch (error) {
    return { fail: `listSubscriptionCharges: ${technicalMessage(error)}` };
  }
  const next = charges
    .filter((c) => !c.deleted && c.id !== meta.payment_id && c.dueDate > due)
    .map((c) => c.dueDate)
    .sort()[0];
  if (!next) return { fail: "próxima cobrança da assinatura ainda não gerada no Asaas" };
  return { due, next };
}

function technicalMessage(error: unknown): string {
  if (error instanceof BillingError) return `${error.kind}${error.httpStatus ? ` (HTTP ${error.httpStatus})` : ""}`;
  if (error instanceof RetryLater) return error.message;
  if (error instanceof Error && error.name === "MissingConfigError") return error.message;
  return "erro interno";
}
