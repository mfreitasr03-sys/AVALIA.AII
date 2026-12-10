// Normalização dos eventos de webhook do Asaas (funções puras, sem I/O).
//
// Transforma o corpo recebido num evento financeiro neutro, com só os metadados necessários.
// NÃO decide efeitos sobre créditos: isso é apply_payment_event (banco). Aqui só se decide QUAL ação
// normalizada o evento representa. Idempotência e ordem são garantidas pelo banco: a mesma cobrança
// confirmada duas vezes (PAYMENT_CONFIRMED + PAYMENT_RECEIVED no cartão) chega como "duplicate", e
// eventos atrasados não regridem o estado ("ignored_stale").
//
// Regras de concessão por forma de pagamento:
//   cartão (CREDIT_CARD)  PAYMENT_CONFIRMED → confirmed  (PAYMENT_RECEIVED depois → confirmed, deduplicado)
//   Pix e boleto          PAYMENT_RECEIVED  → confirmed  (PAYMENT_CONFIRMED → apenas registrado, sem efeito)
//
// Dados pessoais: o corpo do Asaas traz nome, e-mail, CPF/CNPJ do pagador, dados de cartão e de Pix.
// Nada disso é lido: o schema só extrai ids, valores, datas, forma de pagamento e status.

import { z } from "zod";
import { ownValue, reaisToCents } from "./asaas";
import type { PaymentMethod } from "./types";

/**
 * Ações financeiras (vão para apply_payment_event). "restored" entrou aqui na C4b-2 (E7):
 * uma cobrança removida e restaurada, paga depois, deve conceder (E6 X3c) — antes era só
 * conciliação e o pagamento posterior caía em ignored_stale sem franquia.
 */
export type FinancialAction = "confirmed" | "overdue" | "refunded" | "canceled" | "restored";
/**
 * Ações de assinatura (vão para apply_subscription_event, C4b-3/E8 — só decisão, nunca efeito
 * local). O provedor emite CREATED/UPDATED/INACTIVATED/DELETED (docs Asaas 2026-08-27); NÃO
 * existe SUBSCRIPTION_CANCELED — a premissa da C4b-3 original estava errada e foi corrigida
 * pela documentação oficial. O status do payload não é usado na decisão: UPDATED/INACTIVATED
 * leem a assinatura de volta (GET — D3: o payload é foto da entrega, não da operação).
 */
export type SubscriptionAction = "created" | "updated" | "inactivated" | "deleted";
export type ReconcileReason = "partial_refund" | "refund_in_progress" | "received_in_cash_undone" | "unsupported_method";
export type DisputeStage = "requested" | "in_dispute" | "awaiting_reversal";

/** Fatos da cobrança necessários ao processamento financeiro (sem dados pessoais). */
export type ChargeFacts = {
  paymentId: string;
  customerId: string;
  subscriptionId: string | null;
  /** Forma de pagamento da cobrança; "other" para formas que o Avalia.AI não vende (ex.: débito, transferência). */
  method: PaymentMethod | "other";
  amountCents: number;
  /** Vencimento atual (YYYY-MM-DD). */
  dueDate: string;
  /** Vencimento original, quando o Asaas informa (YYYY-MM-DD). */
  originalDueDate: string | null;
  externalReference: string | null;
};

/** Fatos da assinatura necessários ao processamento de SUBSCRIPTION_* (sem dados pessoais). */
export type SubscriptionFacts = {
  subscriptionId: string;
  customerId: string;
  /** Status cru do payload (ex.: "ACTIVE"); a decisão usa o estado lido de volta (GET). */
  status: string;
  amountCents: number;
  /** Próximo vencimento (YYYY-MM-DD). */
  nextDueDate: string | null;
  /** Assinatura removida no provedor (true em SUBSCRIPTION_DELETED). */
  deleted: boolean;
  externalReference: string | null;
};

type Base = { eventId: string; eventType: string; occurredAt: string | null };

export type NormalizedAsaasEvent =
  /** Muda o estado financeiro via apply_payment_event. */
  | (Base & { kind: "financial"; action: FinancialAction; charge: ChargeFacts })
  /** Observação sobre a assinatura vigente via apply_subscription_event (só decisão, sem efeito local). */
  | (Base & { kind: "subscription"; action: SubscriptionAction; subscription: SubscriptionFacts })
  /** Exige conferência humana; não aplica efeito automático (C3c registra como reconcile_*). */
  | (Base & { kind: "reconcile"; reason: ReconcileReason; charge: ChargeFacts })
  /** Chargeback: identificado, sem efeito financeiro nesta etapa. */
  | (Base & { kind: "dispute"; stage: DisputeStage; charge: ChargeFacts })
  /** Relevante, mas sem efeito: PAYMENT_CONFIRMED de Pix/boleto (a concessão vem no PAYMENT_RECEIVED). */
  | (Base & { kind: "recorded"; reason: "awaiting_receipt"; charge: ChargeFacts })
  /** Evento sem efeito financeiro (conhecido e irrelevante, ou desconhecido). Nunca concede crédito. */
  | (Base & { kind: "ignored"; reason: "irrelevant" | "unknown" });

export type NormalizeResult = { ok: true; event: NormalizedAsaasEvent } | { ok: false; issues: string[] };

// ---------------------------------------------------------------------------
// Tabelas de eventos
// ---------------------------------------------------------------------------

/** Eventos conhecidos sem efeito financeiro no Avalia.AI. */
export const IRRELEVANT_ASAAS_EVENTS = new Set([
  "PAYMENT_CREATED",
  "PAYMENT_UPDATED",
  "PAYMENT_AWAITING_RISK_ANALYSIS",
  "PAYMENT_APPROVED_BY_RISK_ANALYSIS",
  "PAYMENT_REPROVED_BY_RISK_ANALYSIS",
  "PAYMENT_AUTHORIZED",
  "PAYMENT_CREDIT_CARD_CAPTURE_REFUSED",
  "PAYMENT_ANTICIPATED",
  "PAYMENT_REFUND_DENIED",
  "PAYMENT_DUNNING_REQUESTED",
  "PAYMENT_DUNNING_RECEIVED",
  "PAYMENT_BANK_SLIP_CANCELLED",
  "PAYMENT_BANK_SLIP_VIEWED",
  "PAYMENT_CHECKOUT_VIEWED",
  "PAYMENT_SPLIT_CANCELLED",
  "PAYMENT_SPLIT_DIVERGENCE_BLOCK",
  "PAYMENT_SPLIT_DIVERGENCE_BLOCK_FINISHED",
  "PAYMENT_SPLIT_DONE",
]);

const RECONCILE_EVENTS: Record<string, ReconcileReason> = {
  PAYMENT_PARTIALLY_REFUNDED: "partial_refund",
  PAYMENT_REFUND_IN_PROGRESS: "refund_in_progress",
  PAYMENT_RECEIVED_IN_CASH_UNDONE: "received_in_cash_undone",
};

const DISPUTE_EVENTS: Record<string, DisputeStage> = {
  PAYMENT_CHARGEBACK_REQUESTED: "requested",
  PAYMENT_CHARGEBACK_DISPUTE: "in_dispute",
  PAYMENT_AWAITING_CHARGEBACK_REVERSAL: "awaiting_reversal",
};

// PAYMENT_RESTORED é financeiro desde a C4b-2 (E7): apply_payment_event tem o ramo 'restored'.
const STATE_EVENTS = new Set([
  "PAYMENT_CONFIRMED",
  "PAYMENT_RECEIVED",
  "PAYMENT_OVERDUE",
  "PAYMENT_REFUNDED",
  "PAYMENT_DELETED",
  "PAYMENT_RESTORED",
]);

/** Eventos de assinatura do Asaas (C4b-3/E8): SUBSCRIPTION_CANCELED não existe no provedor. */
const SUBSCRIPTION_EVENTS: Record<string, SubscriptionAction> = {
  SUBSCRIPTION_CREATED: "created",
  SUBSCRIPTION_UPDATED: "updated",
  SUBSCRIPTION_INACTIVATED: "inactivated",
  SUBSCRIPTION_DELETED: "deleted",
};

/** Eventos de Split de assinatura: conhecidos, sem efeito no Avalia.AI (sem split). */
const SUBSCRIPTION_SPLIT_EVENTS = new Set([
  "SUBSCRIPTION_SPLIT_CREATED",
  "SUBSCRIPTION_SPLIT_UPDATED",
  "SUBSCRIPTION_SPLIT_REMOVED",
]);

const METHOD: Record<string, PaymentMethod> = { CREDIT_CARD: "card", PIX: "pix", BOLETO: "boleto", UNDEFINED: "any" };

// ---------------------------------------------------------------------------
// Schemas (só os campos usados; o resto do corpo é descartado)
// ---------------------------------------------------------------------------

const isoDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);
const envelope = z.object({
  id: z.string().trim().min(1).max(200),
  event: z.string().trim().min(1).max(100),
  dateCreated: z.string().trim().min(1).max(40).nullish(),
});
const payment = z.object({
  id: z.string().trim().min(1).max(100),
  customer: z.string().trim().min(1).max(100),
  subscription: z.string().trim().min(1).max(100).nullish(),
  billingType: z.string().trim().min(1).max(40),
  value: z.number().positive(),
  dueDate: isoDate,
  originalDueDate: isoDate.nullish(),
  externalReference: z.string().max(255).nullish(),
});
const withPayment = envelope.extend({ payment });
// Payload de assinatura (docs Asaas 2026-08-27): sem endDate — o fim é lido de volta (GET).
const subscription = z.object({
  id: z.string().trim().min(1).max(100),
  customer: z.string().trim().min(1).max(100),
  status: z.string().trim().min(1).max(40),
  value: z.number().positive(),
  nextDueDate: isoDate.nullish(),
  deleted: z.boolean().nullish(),
  externalReference: z.string().max(255).nullish(),
});
const withSubscription = envelope.extend({ subscription });

function issuesOf(error: z.ZodError): string[] {
  // Só os caminhos dos campos: as mensagens poderiam repetir valores recebidos.
  return [...new Set(error.issues.map((i) => i.path.join(".") || "(corpo)"))];
}

function chargeFacts(p: z.infer<typeof payment>): ChargeFacts {
  return {
    paymentId: p.id,
    customerId: p.customer,
    subscriptionId: p.subscription ?? null,
    method: ownValue(METHOD, p.billingType) ?? "other",
    amountCents: reaisToCents(p.value),
    dueDate: p.dueDate,
    originalDueDate: p.originalDueDate ?? null,
    externalReference: p.externalReference || null,
  };
}

function subscriptionFacts(s: z.infer<typeof subscription>): SubscriptionFacts {
  return {
    subscriptionId: s.id,
    customerId: s.customer,
    status: s.status,
    amountCents: reaisToCents(s.value),
    nextDueDate: s.nextDueDate ?? null,
    deleted: s.deleted ?? false,
    externalReference: s.externalReference || null,
  };
}

// ---------------------------------------------------------------------------
// Normalização
// ---------------------------------------------------------------------------

/** Valida e normaliza o corpo de um webhook do Asaas. Função pura. */
export function normalizeAsaasEvent(body: unknown): NormalizeResult {
  const head = envelope.safeParse(body);
  if (!head.success) return { ok: false, issues: issuesOf(head.error) };
  const base: Base = { eventId: head.data.id, eventType: head.data.event, occurredAt: head.data.dateCreated ?? null };
  const type = head.data.event;

  // Eventos de assinatura (C4b-3/E8): o objeto é "subscription", não "payment".
  if (type.startsWith("SUBSCRIPTION_")) {
    if (Object.hasOwn(SUBSCRIPTION_EVENTS, type)) {
      const full = withSubscription.safeParse(body);
      if (!full.success) return { ok: false, issues: issuesOf(full.error) };
      return {
        ok: true,
        event: { ...base, kind: "subscription", action: SUBSCRIPTION_EVENTS[type]!, subscription: subscriptionFacts(full.data.subscription) },
      };
    }
    return { ok: true, event: { ...base, kind: "ignored", reason: SUBSCRIPTION_SPLIT_EVENTS.has(type) ? "irrelevant" : "unknown" } };
  }

  const relevant = STATE_EVENTS.has(type) || Object.hasOwn(RECONCILE_EVENTS, type) || Object.hasOwn(DISPUTE_EVENTS, type);
  if (!relevant) {
    return { ok: true, event: { ...base, kind: "ignored", reason: IRRELEVANT_ASAAS_EVENTS.has(type) ? "irrelevant" : "unknown" } };
  }

  // Eventos relevantes exigem os campos financeiros completos
  const full = withPayment.safeParse(body);
  if (!full.success) return { ok: false, issues: issuesOf(full.error) };
  const charge = chargeFacts(full.data.payment);

  if (Object.hasOwn(RECONCILE_EVENTS, type)) {
    return { ok: true, event: { ...base, kind: "reconcile", reason: RECONCILE_EVENTS[type]!, charge } };
  }
  if (Object.hasOwn(DISPUTE_EVENTS, type)) {
    return { ok: true, event: { ...base, kind: "dispute", stage: DISPUTE_EVENTS[type]!, charge } };
  }

  switch (type) {
    case "PAYMENT_CONFIRMED":
      if (charge.method === "card") return { ok: true, event: { ...base, kind: "financial", action: "confirmed", charge } };
      if (charge.method === "pix" || charge.method === "boleto") {
        return { ok: true, event: { ...base, kind: "recorded", reason: "awaiting_receipt", charge } };
      }
      return { ok: true, event: { ...base, kind: "reconcile", reason: "unsupported_method", charge } };
    case "PAYMENT_RECEIVED":
      if (charge.method === "card" || charge.method === "pix" || charge.method === "boleto") {
        return { ok: true, event: { ...base, kind: "financial", action: "confirmed", charge } };
      }
      return { ok: true, event: { ...base, kind: "reconcile", reason: "unsupported_method", charge } };
    case "PAYMENT_OVERDUE":
      return { ok: true, event: { ...base, kind: "financial", action: "overdue", charge } };
    case "PAYMENT_REFUNDED":
      return { ok: true, event: { ...base, kind: "financial", action: "refunded", charge } };
    case "PAYMENT_RESTORED":
      return { ok: true, event: { ...base, kind: "financial", action: "restored", charge } };
    default: // PAYMENT_DELETED
      return { ok: true, event: { ...base, kind: "financial", action: "canceled", charge } };
  }
}
