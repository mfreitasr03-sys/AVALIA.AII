import "server-only";
// Início da assinatura (C4a). Sem tela: chamado pela ação de servidor da C4b.
//
// Passos (cada um retomável; nova tentativa reaproveita a MESMA linha pending e a MESMA referência):
//   1. begin_subscription_checkout   → linha do histórico (id = externalReference da assinatura), vencimento e
//                                       reserva de execução (token). Outra execução em curso → in_progress, sem
//                                       nenhuma chamada ao provedor (evita dois clientes/assinaturas na corrida
//                                       busca → criação). Vínculos exigem o token (fencing); liberada no fim.
//                                       A ação que chama precisa terminar antes do prazo da reserva (120 s).
//   2. cliente no provedor            → reaproveita o gravado; senão procura por business_id; senão cria
//   3. vínculo do cliente             → gravado antes de criar a assinatura (o processador confere o cliente)
//   4. assinatura no provedor         → já vinculada? usa. Senão procura pela referência; senão cria
//   5. vínculo da assinatura          → subscriptions.provider_subscription_id gravado; evento que chegue antes
//                                       fica pendente na fila e é retomado pelo job da C3d
//   6. primeira cobrança              → link de pagamento (pode ainda não ter sido gerada)
//
// Criação com resultado incerto nunca é repetida às cegas: procura pela referência antes; sem encontrar,
// devolve retry (a próxima tentativa procura de novo antes de criar). Dados do pagador (nome, CPF/CNPJ,
// e-mail) só vão ao provedor: não são gravados nem registrados em log.

import { PLANS, type Plan } from "@anota/shared";
import { z } from "zod";
import type { AdminClient } from "@/lib/supabase/admin";
import type { Database } from "@/types/database";
import { BillingError, type BillingCustomer, type BillingProvider, type BillingSubscription, type PaymentMethod } from "./types";

export const payerSchema = z.object({
  name: z.string().trim().min(2).max(255),
  document: z.string().transform((v) => v.replace(/\D/g, "")).pipe(z.string().regex(/^(\d{11}|\d{14})$/)),
  email: z.string().trim().email().max(255).optional(),
});
export type Payer = z.input<typeof payerSchema>;

export type StartSubscriptionInput = {
  businessId: string;
  plan: Plan;
  /** Obrigatório e sem padrão: a forma de pagamento depende da validação da recorrência no Asaas. */
  method: PaymentMethod;
  payer: Payer;
};

export type StartSubscriptionResult =
  | { status: "checkout"; subscriptionRowId: string; checkoutUrl: string; dueDate: string }
  /** Assinatura criada e vinculada; a primeira cobrança ainda não apareceu no provedor. */
  | { status: "awaiting_charge"; subscriptionRowId: string; dueDate: string }
  | { status: "refused"; reason: "already_subscribed" | "plan_mismatch" | "previous_open" | "provider_conflict" | "unknown_business" | "invalid_payer" }
  /** Outra execução do mesmo checkout está em andamento: nada foi feito; tentar depois. */
  | { status: "in_progress" }
  /** Falha temporária ou resultado incerto sem confirmação: tentar de novo (reaproveita o mesmo checkout). */
  | { status: "retry"; step: SubscribeStep; reason: string }
  /** Inconsistência que exige conciliação manual (nada é sobrescrito). */
  | { status: "conflict"; step: SubscribeStep; reason: string };

export type SubscribeStep = "begin" | "customer" | "link_customer" | "subscription" | "link_subscription" | "first_charge";

type Begin = Database["public"]["Functions"]["begin_subscription_checkout"]["Returns"][number];

class StepError extends Error {
  constructor(
    readonly outcome: "retry" | "conflict",
    readonly step: SubscribeStep,
    reason: string,
  ) {
    super(reason);
  }
}

export async function startSubscription(
  admin: AdminClient,
  provider: () => BillingProvider,
  input: StartSubscriptionInput,
): Promise<StartSubscriptionResult> {
  const payer = payerSchema.safeParse(input.payer);
  if (!payer.success) return { status: "refused", reason: "invalid_payer" };

  let lease: { rowId: string; token: string } | null = null;
  try {
    // 1. linha do histórico
    const { data, error } = await admin.rpc("begin_subscription_checkout", { p_business_id: input.businessId, p_plan: input.plan });
    if (error) throw new StepError("retry", "begin", `begin_subscription_checkout: ${error.code ?? "erro"}`);
    const begin: Begin | undefined = data?.[0];
    if (!begin) throw new StepError("retry", "begin", "begin_subscription_checkout sem resultado");
    if (begin.status === "in_progress") return { status: "in_progress" };
    if (begin.status !== "ok") return { status: "refused", reason: begin.status };
    const rowId = begin.row_id!;
    const dueDate = begin.first_due_date!;
    lease = { rowId, token: begin.checkout_token! };
    let billing: BillingProvider;
    try {
      billing = provider();
    } catch (e) {
      throw new StepError("conflict", "customer", technical(e)); // configuração ausente: nenhuma requisição feita
    }

    // 2-3. cliente
    let customerId = begin.provider_customer_id;
    if (!customerId) {
      const customer = await ensureCustomer(billing, input.businessId, payer.data);
      customerId = customer.id;
    }
    await link(admin, lease, customerId, null, "link_customer");

    // 4-5. assinatura
    let subscriptionId = begin.provider_subscription_id;
    if (!subscriptionId) {
      const subscription = await ensureSubscription(billing, rowId, customerId, input, dueDate);
      subscriptionId = subscription.id;
    }
    await link(admin, lease, customerId, subscriptionId, "link_subscription");

    // 6. primeira cobrança (gerada pelo provedor ao criar a assinatura; pode demorar)
    let charges;
    try {
      charges = await billing.listSubscriptionCharges(subscriptionId);
    } catch (e) {
      throw new StepError("retry", "first_charge", technical(e));
    }
    const first = charges.find((c) => !c.deleted && c.checkoutUrl);
    if (!first?.checkoutUrl) return { status: "awaiting_charge", subscriptionRowId: rowId, dueDate };
    return { status: "checkout", subscriptionRowId: rowId, checkoutUrl: first.checkoutUrl, dueDate };
  } catch (e) {
    if (e instanceof StepError) return { status: e.outcome, step: e.step, reason: e.message };
    throw e;
  } finally {
    // Melhor esforço: se falhar, a reserva vence pelo prazo.
    if (lease) await admin.rpc("release_subscription_checkout", { p_row_id: lease.rowId, p_token: lease.token }).then(() => undefined, () => undefined);
  }
}

async function ensureCustomer(
  billing: BillingProvider,
  businessId: string,
  payer: z.output<typeof payerSchema>,
): Promise<BillingCustomer> {
  const existing = await find("customer", () => billing.findCustomerByExternalReference(businessId));
  if (existing) return existing;
  try {
    return await billing.createCustomer({ name: payer.name, document: payer.document, email: payer.email, externalReference: businessId });
  } catch (e) {
    if (e instanceof BillingError && e.uncertain) {
      // Pode ter sido criado: confirmar pela referência antes de qualquer nova criação.
      const created = await find("customer", () => billing.findCustomerByExternalReference(businessId));
      if (created) return created;
      throw new StepError("retry", "customer", "criação do cliente sem confirmação; nova tentativa procura antes de criar");
    }
    throw fromBilling("customer", e);
  }
}

async function ensureSubscription(
  billing: BillingProvider,
  rowId: string,
  customerId: string,
  input: StartSubscriptionInput,
  dueDate: string,
): Promise<BillingSubscription> {
  const check = (s: BillingSubscription) => {
    if (s.customerId !== customerId) throw new StepError("conflict", "subscription", "assinatura da referência pertence a outro cliente");
    if (s.amountCents !== PLANS[input.plan].priceCents) throw new StepError("conflict", "subscription", "assinatura da referência com outro valor");
    return s;
  };
  const existing = await find("subscription", () => billing.findSubscriptionByExternalReference(rowId));
  if (existing) return check(existing);
  try {
    return check(
      await billing.createSubscription({
        customerId,
        amountCents: PLANS[input.plan].priceCents,
        method: input.method,
        nextDueDate: dueDate,
        description: `Anota.Ai — plano ${PLANS[input.plan].label}`,
        externalReference: rowId,
      }),
    );
  } catch (e) {
    if (e instanceof StepError) throw e;
    if (e instanceof BillingError && e.uncertain) {
      const created = await find("subscription", () => billing.findSubscriptionByExternalReference(rowId));
      if (created) return check(created);
      throw new StepError("retry", "subscription", "criação da assinatura sem confirmação; nova tentativa procura antes de criar");
    }
    throw fromBilling("subscription", e);
  }
}

async function find<T>(step: "customer" | "subscription", fn: () => Promise<T | null>): Promise<T | null> {
  try {
    return await fn();
  } catch (e) {
    throw fromBilling(step, e);
  }
}

async function link(
  admin: AdminClient,
  lease: { rowId: string; token: string },
  customerId: string,
  subscriptionId: string | null,
  step: SubscribeStep,
) {
  const { data, error } = await admin.rpc("link_billing_subscription", {
    p_row_id: lease.rowId,
    p_token: lease.token,
    p_customer_id: customerId,
    p_subscription_id: subscriptionId,
  });
  if (error) throw new StepError("retry", step, `link_billing_subscription: ${error.code ?? "erro"}`);
  // Reserva assumida por outra execução (prazo vencido): não grava nada; a outra conclui.
  if (data === "lost") throw new StepError("retry", step, "reserva do checkout assumida por outra execução");
  if (data !== "linked") throw new StepError("conflict", step, `link_billing_subscription: ${String(data)}`);
}

function fromBilling(step: SubscribeStep, e: unknown): StepError {
  if (e instanceof BillingError && (e.kind === "conflict" || e.kind === "rejected" || e.kind === "auth" || e.kind === "config")) {
    return new StepError("conflict", step, technical(e));
  }
  return new StepError("retry", step, technical(e));
}

function technical(e: unknown): string {
  if (e instanceof BillingError) return `${e.kind}${e.httpStatus ? ` (HTTP ${e.httpStatus})` : ""}`;
  if (e instanceof Error && e.name === "MissingConfigError") return e.message;
  return "erro interno";
}
