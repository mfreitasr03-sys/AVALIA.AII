// Peças puras do webhook do Asaas (C3c): registro mínimo, leitura do registro, data local e catálogo.
// Sem I/O: o processamento com banco e provedor fica em process-events.ts.

import { PLANS, type Plan } from "@avalia/shared";
import { z } from "zod";
import type { NormalizedAsaasEvent } from "./asaas-events";

// ---------------------------------------------------------------------------
// Registro mínimo em webhook_events.payload
// ---------------------------------------------------------------------------

/**
 * Só referências nos formatos que o próprio Avalia.AI gera: uuid (assinatura) ou pack:<business_id>:<purchase_id>,
 * com os dois identificadores em uuid (gerados pelo servidor; nunca informados pelo usuário).
 * Qualquer outro valor (texto livre, CPF, telefone, formatos incompletos) é guardado como null.
 */
const UUID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
const PACK_REFERENCE = new RegExp(`^pack:(${UUID}):${UUID}$`);
const UUID_REFERENCE = new RegExp(`^${UUID}$`);
export function safeExternalReference(reference: string | null): string | null {
  return reference && (UUID_REFERENCE.test(reference) || PACK_REFERENCE.test(reference)) ? reference : null;
}

const financialMetadataSchema = z.object({
  kind: z.enum(["financial", "reconcile", "dispute"]),
  action: z.enum(["confirmed", "overdue", "refunded", "canceled", "restored"]).nullable(),
  reason: z.string().regex(/^[a-z0-9_]+$/).nullable(),
  payment_id: z.string().min(1),
  customer_id: z.string().min(1),
  subscription_id: z.string().min(1).nullable(),
  method: z.enum(["card", "pix", "boleto", "any", "other"]),
  amount_cents: z.number().int().positive(),
  due_date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
  original_due_date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).nullable(),
  external_reference: z.string().nullable(),
  occurred_at: z.string().nullable(),
});

/**
 * Metadados de assinatura (C4b-3/E8): provider_status é o status do payload normalizado
 * (ACTIVE→active, INACTIVE→inactive, EXPIRED→expired; 'deleted' quando deleted=true; null
 * quando desconhecido) — a decisão usa o estado lido de volta (GET), não este campo.
 */
const subscriptionMetadataSchema = z.object({
  kind: z.literal("subscription"),
  action: z.enum(["created", "updated", "inactivated", "deleted"]),
  reason: z.null(),
  subscription_id: z.string().min(1),
  customer_id: z.string().min(1),
  provider_status: z.enum(["active", "inactive", "expired", "deleted"]).nullable(),
  amount_cents: z.number().int().positive(),
  next_due_date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).nullable(),
  external_reference: z.string().nullable(),
  occurred_at: z.string().nullable(),
});

const metadataSchema = z.union([financialMetadataSchema, subscriptionMetadataSchema]);
export type AsaasEventMetadata = z.infer<typeof metadataSchema>;
/** Metadados de cobrança (financial/reconcile/dispute) — sem os de assinatura. */
export type FinancialEventMetadata = Extract<AsaasEventMetadata, { kind: "financial" | "reconcile" | "dispute" }>;

/** Status do payload de assinatura normalizado para o metadado (null = desconhecido). */
export function subscriptionProviderStatus(
  status: string,
  deleted: boolean,
): "active" | "inactive" | "expired" | "deleted" | null {
  if (deleted) return "deleted";
  if (status === "ACTIVE") return "active";
  if (status === "INACTIVE") return "inactive";
  if (status === "EXPIRED") return "expired";
  return null;
}

/**
 * Metadados a persistir. null = evento sem efeito que não é registrado (ignored: irrelevante/
 * desconhecido; recorded: PAYMENT_CONFIRMED de Pix/boleto). Eventos de assinatura SÃO gravados
 * (E8) — a rota já processa qualquer evento gravado via processBillingEvent, sem mudança nela.
 * Nunca inclui nome, e-mail, CPF/CNPJ, cartão, Pix nem o corpo bruto.
 */
export function toEventMetadata(event: NormalizedAsaasEvent): AsaasEventMetadata | null {
  if (event.kind === "ignored" || event.kind === "recorded") return null;
  if (event.kind === "subscription") {
    const s = event.subscription;
    return {
      kind: "subscription",
      action: event.action,
      reason: null,
      subscription_id: s.subscriptionId,
      customer_id: s.customerId,
      provider_status: subscriptionProviderStatus(s.status, s.deleted),
      amount_cents: s.amountCents,
      next_due_date: s.nextDueDate,
      external_reference: safeExternalReference(s.externalReference),
      occurred_at: event.occurredAt && /^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2})?$/.test(event.occurredAt) ? event.occurredAt : null,
    };
  }
  const c = event.charge;
  return {
    kind: event.kind,
    action: event.kind === "financial" ? event.action : null,
    reason: event.kind === "reconcile" ? event.reason : event.kind === "dispute" ? `dispute_${event.stage}` : null,
    payment_id: c.paymentId,
    customer_id: c.customerId,
    subscription_id: c.subscriptionId,
    method: c.method,
    amount_cents: c.amountCents,
    due_date: c.dueDate,
    original_due_date: c.originalDueDate,
    external_reference: safeExternalReference(c.externalReference),
    occurred_at: event.occurredAt && /^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2})?$/.test(event.occurredAt) ? event.occurredAt : null,
  };
}

export function parseEventMetadata(payload: unknown): AsaasEventMetadata | null {
  const parsed = metadataSchema.safeParse(payload);
  return parsed.success ? parsed.data : null;
}

// ---------------------------------------------------------------------------
// Data/hora local do Asaas → instante (America/Sao_Paulo explícito)
// ---------------------------------------------------------------------------

const SP_PARTS = new Intl.DateTimeFormat("en-US", {
  timeZone: "America/Sao_Paulo",
  hourCycle: "h23",
  year: "numeric",
  month: "2-digit",
  day: "2-digit",
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
});

function spWallClockMs(instantMs: number): number {
  const parts = Object.fromEntries(SP_PARTS.formatToParts(new Date(instantMs)).map((p) => [p.type, p.value]));
  return Date.UTC(+parts.year!, +parts.month! - 1, +parts.day!, +parts.hour!, +parts.minute!, +parts.second!);
}

/**
 * "YYYY-MM-DD HH:mm[:ss]" sem fuso, interpretado como hora de America/Sao_Paulo → ISO UTC.
 * O deslocamento vem do Intl (não presume -03:00). Formato inválido → null.
 */
export function saoPauloLocalToIso(local: string | null): string | null {
  const m = local?.match(/^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?$/);
  if (!m) return null;
  const [y, mo, d, h, mi, s] = [m[1], m[2], m[3], m[4], m[5], m[6] ?? "0"].map(Number) as [number, number, number, number, number, number];
  const wall = Date.UTC(y, mo - 1, d, h, mi, s);
  if (Number.isNaN(wall) || new Date(wall).getUTCDate() !== d || new Date(wall).getUTCMonth() !== mo - 1) return null;
  // Duas iterações resolvem o deslocamento (inclusive se houver horário de verão no futuro).
  let instant = wall;
  for (let i = 0; i < 2; i += 1) instant = wall - (spWallClockMs(instant) - instant);
  return new Date(instant).toISOString();
}

// ---------------------------------------------------------------------------
// Catálogo: identificar plano e pacote pelo valor (o banco valida de novo)
// ---------------------------------------------------------------------------

export function planForSubscriptionAmount(amountCents: number): Plan | null {
  const match = (Object.keys(PLANS) as Plan[]).filter((p) => PLANS[p].priceCents === amountCents);
  return match.length === 1 ? match[0]! : null;
}

export function packForAmount(amountCents: number): { plan: Plan; credits: number } | null {
  const match = (Object.keys(PLANS) as Plan[]).filter((p) => PLANS[p].pack.priceCents === amountCents);
  return match.length === 1 ? { plan: match[0]!, credits: PLANS[match[0]!].pack.credits } : null;
}

/** Pacote: externalReference "pack:<business_id uuid>:<purchase_id uuid>" (a C4 gera o purchase_id no servidor). */
export function businessFromPackReference(reference: string | null): string | null {
  return reference?.match(PACK_REFERENCE)?.[1] ?? null;
}
