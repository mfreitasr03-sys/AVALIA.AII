import "server-only";
// Compra de pacote adicional (C4e). Sem tela: chamado pela ação de servidor da E9.
//
// Passos (cada um retomável; nova tentativa reaproveita a MESMA compra pendente e a MESMA referência):
//   1. begin_pack_purchase        → linha da intenção em pack_purchases (o id da linha é o purchase_id
//                                    da referência "pack:<business_id>:<purchase_id>"), valor e créditos
//                                    do catálogo (plan_offer, no banco), vencimento de hoje (SP) e a
//                                    reserva de execução (token). Outra execução em curso → in_progress,
//                                    sem nenhuma chamada ao provedor. Exige o cliente do provedor já
//                                    vinculado pelo checkout (C4a): sem ele → no_customer.
//   2. cobrança no provedor       → já vinculada? usa. Senão procura pela referência; senão cria.
//   3. vínculo da cobrança        → link_pack_charge grava o id e marca a compra 'charged'. O pagamento
//                                    e a concessão do pacote continuam na C3 (webhook →
//                                    apply_payment_event): evento que chegue antes do vínculo fica
//                                    pendente na fila e é retomado pelo job da C3d.
//
// Criação: marcador persistente gravado ANTES da chamada ao provedor (mark_pack_charge_creation),
// como na C4a. O Asaas não é idempotente por externalReference, a busca não tem consistência imediata
// garantida e uma chamada abortada por timeout pode ser concluída depois; com criação anterior não
// confirmada, nenhuma execução cria de novo (duplicaria a cobrança) — só procura, e devolve
// unconfirmed enquanto não achar. Recusa COMPROVADA (HTTP 400 com erros do Asaas, 401/403) encerra a
// compra como 'failed', sem resíduo bloqueante: uma compra nova é outra linha, com outra referência.

import { PLANS, type Plan } from "@avalia/shared";
import type { AdminClient } from "@/lib/supabase/admin";
import type { Database } from "@/types/database";
import { BillingError, type BillingCharge, type BillingProvider, type PaymentMethod } from "./types";

export type PurchasePackInput = {
  businessId: string;
  /** Plano do pacote (o pacote é o adicional desse plano no catálogo). */
  plan: Plan;
  /** Obrigatório e sem padrão: a forma de pagamento depende da validação no Asaas. */
  method: PaymentMethod;
};

export type PurchaseStep = "begin" | "charge" | "link";

export type PurchasePackResult =
  | { status: "charged"; purchaseId: string; chargeId: string; checkoutUrl: string | null; dueDate: string }
  | {
      status: "refused";
      reason: "no_customer" | "provider_conflict" | "unknown_business" | "plan_mismatch" | "provider_refused";
      purchaseId?: string;
    }
  /** Outra execução da mesma compra está em andamento: nada foi feito; tentar depois. */
  | { status: "in_progress"; purchaseId?: string }
  /**
   * Criação anterior da cobrança sem confirmação (timeout, rede, 5xx, execução interrompida ou ainda em
   * andamento): nenhuma nova criação é feita. Tentar de novo só consulta; a retomada automática é do job
   * de retomada (resumeUnconfirmedPackPurchases). Se a cobrança nunca aparecer, conciliação manual
   * (clear_pack_charge_creation após conferir no provedor).
   */
  | { status: "unconfirmed"; purchaseId: string; reason: string }
  /** Falha temporária: tentar de novo (reaproveita a mesma compra). */
  | { status: "retry"; step: PurchaseStep; reason: string; purchaseId?: string }
  /** Inconsistência que exige conciliação manual (nada é sobrescrito). */
  | { status: "conflict"; step: PurchaseStep; reason: string; purchaseId?: string };

export type ReconcilePackPurchaseResult =
  /** A cobrança da criação incerta foi encontrada e vinculada nesta chamada. */
  | { status: "linked"; purchaseId: string; chargeId: string; checkoutUrl: string | null }
  | { status: "already_charged"; purchaseId: string; chargeId: string }
  /** A busca continua vazia: a criação segue sem confirmação (nunca cria outra cobrança). */
  | { status: "unconfirmed"; purchaseId: string; reason: string }
  | { status: "in_progress"; purchaseId: string }
  /** Compra inexistente ou já encerrada como failed. */
  | { status: "nothing"; purchaseId: string }
  | { status: "retry"; purchaseId: string; reason: string }
  | { status: "conflict"; purchaseId: string; reason: string };

type Begin = Database["public"]["Functions"]["begin_pack_purchase"]["Returns"][number];
type Claim = Database["public"]["Functions"]["claim_pack_purchase"]["Returns"][number];
type Lease = { purchaseId: string; token: string };

class StepError extends Error {
  constructor(
    readonly outcome: "retry" | "conflict" | "unconfirmed" | "refused",
    readonly step: PurchaseStep,
    reason: string,
  ) {
    super(reason);
  }
}

const UNCONFIRMED =
  "criação anterior sem confirmação no provedor; nova criação bloqueada até a cobrança aparecer na busca ou conciliação manual";

/** Referência externa da cobrança avulsa: o formato que o webhook (C3) reconhece como pacote. */
export function packReference(businessId: string, purchaseId: string): string {
  return `pack:${businessId}:${purchaseId}`;
}

export async function purchasePack(
  admin: AdminClient,
  provider: () => BillingProvider,
  input: PurchasePackInput,
): Promise<PurchasePackResult> {
  let lease: Lease | null = null;
  try {
    // 1. linha da intenção (nova ou a pendente reaproveitada) + reserva de execução
    const { data, error } = await admin.rpc("begin_pack_purchase", {
      p_business_id: input.businessId,
      p_plan: input.plan,
      p_method: input.method,
    });
    if (error) throw new StepError("retry", "begin", `begin_pack_purchase: ${error.code ?? "erro"}`);
    const begin: Begin | undefined = data?.[0];
    if (!begin) throw new StepError("retry", "begin", "begin_pack_purchase sem resultado");
    if (begin.status === "in_progress") return { status: "in_progress", purchaseId: begin.purchase_id ?? undefined };
    if (begin.status !== "ok") return { status: "refused", reason: begin.status, purchaseId: begin.purchase_id ?? undefined };
    const purchaseId = begin.purchase_id!;
    lease = { purchaseId, token: begin.purchase_token! };
    let billing: BillingProvider;
    try {
      billing = provider();
    } catch (e) {
      throw new StepError("conflict", "charge", technical(e)); // configuração ausente: nenhuma requisição feita
    }

    // 2-3. cobrança (busca → criação protegida) e vínculo
    const ctx: ChargeContext = {
      businessId: input.businessId,
      purchaseId,
      customerId: begin.provider_customer_id!,
      amountCents: begin.amount_cents!,
      credits: begin.credits!,
      plan: input.plan,
      method: input.method,
      dueDate: begin.due_date!,
    };
    const charge = await ensureCharge(admin, lease, billing, ctx);
    await linkCharge(admin, lease, charge);
    return { status: "charged", purchaseId, chargeId: charge.id, checkoutUrl: charge.checkoutUrl, dueDate: charge.dueDate };
  } catch (e) {
    if (e instanceof StepError) {
      const purchaseId = lease?.purchaseId;
      if (e.outcome === "unconfirmed") return { status: "unconfirmed", purchaseId: purchaseId!, reason: e.message };
      if (e.outcome === "refused") return { status: "refused", reason: "provider_refused", purchaseId };
      return { status: e.outcome, step: e.step, reason: e.message, purchaseId };
    }
    throw e;
  } finally {
    // Melhor esforço: se falhar, a reserva vence pelo prazo.
    if (lease) await admin.rpc("release_pack_purchase", { p_purchase_id: lease.purchaseId, p_token: lease.token }).then(() => undefined, () => undefined);
  }
}

/**
 * Reconciliação de uma compra cuja criação ficou incerta: reserva a compra (claim_pack_purchase) e
 * procura a cobrança pela referência. Encontrou → valida e vincula. Não encontrou → unconfirmed
 * (NUNCA cria outra cobrança). É o caminho do job de retomada e de uma nova tentativa manual.
 */
export async function reconcilePackPurchase(
  admin: AdminClient,
  provider: () => BillingProvider,
  purchaseId: string,
): Promise<ReconcilePackPurchaseResult> {
  let lease: Lease | null = null;
  try {
    const { data, error } = await admin.rpc("claim_pack_purchase", { p_purchase_id: purchaseId });
    if (error) return { status: "retry", purchaseId, reason: `claim_pack_purchase: ${error.code ?? "erro"}` };
    const claim: Claim | undefined = data?.[0];
    if (!claim) return { status: "retry", purchaseId, reason: "claim_pack_purchase sem resultado" };
    if (claim.status === "in_progress") return { status: "in_progress", purchaseId };
    if (claim.status !== "ok") {
      return claim.provider_charge_id
        ? { status: "already_charged", purchaseId, chargeId: claim.provider_charge_id }
        : { status: "nothing", purchaseId };
    }
    lease = { purchaseId, token: claim.purchase_token! };
    if (claim.provider_charge_id) return { status: "already_charged", purchaseId, chargeId: claim.provider_charge_id };

    let billing: BillingProvider;
    try {
      billing = provider();
    } catch (e) {
      return { status: "retry", purchaseId, reason: technical(e) };
    }
    const ctx: ChargeContext = {
      businessId: claim.business_id!,
      purchaseId,
      customerId: claim.provider_customer_id!,
      amountCents: claim.amount_cents!,
      credits: claim.credits!,
      plan: claim.plan!,
      method: "any", // reconciliação nunca cria: a forma de pagamento não é usada
      dueDate: "",
    };
    let charge: BillingCharge | null;
    try {
      charge = await billing.findChargeByExternalReference(packReference(ctx.businessId, purchaseId));
    } catch (e) {
      if (e instanceof BillingError && e.kind === "conflict") return { status: "conflict", purchaseId, reason: technical(e) };
      return { status: "retry", purchaseId, reason: `findChargeByExternalReference: ${technical(e)}` };
    }
    if (!charge) return { status: "unconfirmed", purchaseId, reason: UNCONFIRMED };
    try {
      validateCharge(ctx, charge);
    } catch (e) {
      if (e instanceof StepError) return { status: "conflict", purchaseId, reason: e.message };
      throw e;
    }
    await linkCharge(admin, lease, charge);
    return { status: "linked", purchaseId, chargeId: charge.id, checkoutUrl: charge.checkoutUrl };
  } catch (e) {
    if (e instanceof StepError) {
      if (e.outcome === "retry") return { status: "retry", purchaseId, reason: e.message };
      if (e.outcome === "conflict") return { status: "conflict", purchaseId, reason: e.message };
    }
    throw e;
  } finally {
    if (lease) await admin.rpc("release_pack_purchase", { p_purchase_id: lease.purchaseId, p_token: lease.token }).then(() => undefined, () => undefined);
  }
}

type ChargeContext = {
  businessId: string;
  purchaseId: string;
  customerId: string;
  amountCents: number;
  credits: number;
  plan: Plan;
  method: PaymentMethod;
  dueDate: string;
};

/**
 * Criação protegida pelo marcador persistente (mark_pack_charge_creation), espelho do createOnce da C4a:
 *   1. procura pela referência → achou: usa (o vínculo limpa o marcador)
 *   2. marca a criação com o token → já marcada por tentativa anterior sem confirmação: NÃO cria (unconfirmed)
 *   3. cria → ok: usa | recusa definitiva (HTTP 400 com erros do Asaas, 401/403): encerra a compra como
 *      'failed' | qualquer outro resultado (timeout, rede, 5xx, resposta ilegível, erro inesperado):
 *      procura de novo; sem achar, o marcador fica (unconfirmed)
 */
async function ensureCharge(admin: AdminClient, lease: Lease, billing: BillingProvider, ctx: ChargeContext): Promise<BillingCharge> {
  const reference = packReference(ctx.businessId, ctx.purchaseId);
  const existing = await findCharge(() => billing.findChargeByExternalReference(reference));
  if (existing) {
    validateCharge(ctx, existing);
    return existing;
  }

  const { data: mark, error } = await admin.rpc("mark_pack_charge_creation", { p_purchase_id: lease.purchaseId, p_token: lease.token });
  if (error) throw new StepError("retry", "charge", `mark_pack_charge_creation: ${error.code ?? "erro"}`); // nada criado
  if (mark === "lost") throw new StepError("retry", "charge", "reserva da compra assumida por outra execução");
  if (mark === "already_marked") throw new StepError("unconfirmed", "charge", UNCONFIRMED);
  if (mark === "already_linked") {
    // Vinculada entre a busca e a marcação: busca de novo e usa a cobrança vinculada.
    const linked = await findCharge(() => billing.findChargeByExternalReference(reference));
    if (linked) {
      validateCharge(ctx, linked);
      return linked;
    }
    throw new StepError("retry", "charge", "cobrança vinculada não encontrada na busca");
  }
  if (mark !== "marked") throw new StepError("conflict", "charge", `mark_pack_charge_creation: ${String(mark)}`);

  try {
    const created = await billing.createCharge({
      customerId: ctx.customerId,
      amountCents: ctx.amountCents,
      method: ctx.method,
      dueDate: ctx.dueDate,
      description: `Avalia.AI — pacote de ${ctx.credits} créditos (${PLANS[ctx.plan].label})`,
      externalReference: reference,
    });
    validateCharge(ctx, created);
    return created;
  } catch (e) {
    if (e instanceof StepError) throw e;
    if (isDefiniteRefusal(e)) {
      // O provedor respondeu recusando: nada foi criado. Encerra a compra como 'failed' (sem resíduo:
      // uma compra nova é outra linha). Se o encerramento não registrar, o resultado é retry — o estado
      // da compra não é conhecido o bastante para liberar uma nova.
      const { data: failed, error: failError } = await admin.rpc("fail_pack_purchase", {
        p_purchase_id: lease.purchaseId,
        p_token: lease.token,
        p_error: technical(e),
      });
      if (failError) throw new StepError("retry", "charge", `fail_pack_purchase: ${failError.code ?? "erro"}`);
      if (failed === "lost") throw new StepError("retry", "charge", "reserva da compra assumida por outra execução");
      if (failed !== "failed") throw new StepError("conflict", "charge", `fail_pack_purchase: ${String(failed)}`);
      throw new StepError("refused", "charge", technical(e));
    }
    // Resultado incerto (ou erro inesperado): pode ter sido criada ou ainda estar em processamento.
    const created = await findCharge(() => billing.findChargeByExternalReference(reference)).catch(() => null);
    if (created) {
      validateCharge(ctx, created);
      return created;
    }
    throw new StepError("unconfirmed", "charge", UNCONFIRMED);
  }
}

/** A cobrança da referência precisa ser deste cliente, deste valor e desta compra — senão, conciliação manual. */
function validateCharge(ctx: ChargeContext, charge: BillingCharge): void {
  const reference = packReference(ctx.businessId, ctx.purchaseId);
  if (charge.externalReference !== reference) throw new StepError("conflict", "charge", "cobrança da referência com referência divergente");
  if (charge.customerId !== ctx.customerId) throw new StepError("conflict", "charge", "cobrança da referência pertence a outro cliente");
  if (charge.amountCents !== ctx.amountCents) throw new StepError("conflict", "charge", "cobrança da referência com outro valor");
}

async function findCharge(fn: () => Promise<BillingCharge | null>): Promise<BillingCharge | null> {
  try {
    return await fn();
  } catch (e) {
    if (e instanceof BillingError && e.kind === "conflict") throw new StepError("conflict", "charge", technical(e));
    throw new StepError("retry", "charge", technical(e));
  }
}

async function linkCharge(admin: AdminClient, lease: Lease, charge: BillingCharge): Promise<void> {
  const { data, error } = await admin.rpc("link_pack_charge", {
    p_purchase_id: lease.purchaseId,
    p_token: lease.token,
    p_charge_id: charge.id,
    p_customer_id: charge.customerId,
  });
  if (error) throw new StepError("retry", "link", `link_pack_charge: ${error.code ?? "erro"}`);
  // Reserva assumida por outra execução (prazo vencido): não grava nada; a outra conclui.
  if (data === "lost") throw new StepError("retry", "link", "reserva da compra assumida por outra execução");
  if (data !== "linked") throw new StepError("conflict", "link", `link_pack_charge: ${String(data)}`);
}

/**
 * Só estas respostas provam que a criação NÃO ocorreu (a compra pode ser encerrada como 'failed'):
 *   - HTTP 400 com erros de validação do próprio Asaas (corpo `errors[].code`);
 *   - HTTP 401/403: autenticação/autorização recusada antes de qualquer processamento.
 * Todo o resto preserva o marcador (unconfirmed): 429, 404, 408, 409, 422, outros 4xx, 400 sem erros
 * do Asaas, 5xx, timeout, rede e erros inesperados. (Mesmo critério da C4a.)
 */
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
