// Contrato de cobrança independente de provedor (Asaas hoje; outro amanhã).
// As camadas de negócio só conhecem estes tipos: nada específico do provedor sai daqui.
// Valores sempre em centavos; datas de vencimento em "YYYY-MM-DD" (data civil, sem fuso).

export type PaymentMethod = "pix" | "card" | "boleto" | "any";

export type BillingCustomer = {
  id: string;
  externalReference: string | null;
  deleted: boolean;
};

export type BillingSubscriptionStatus = "active" | "inactive" | "expired";

export type BillingSubscription = {
  id: string;
  customerId: string;
  status: BillingSubscriptionStatus;
  amountCents: number;
  cycle: "monthly";
  method: PaymentMethod;
  nextDueDate: string;
  externalReference: string | null;
  deleted: boolean;
};

export type BillingChargeStatus =
  | "pending"
  | "confirmed" // pago, saldo ainda não disponível
  | "received" // pago e disponível
  | "overdue"
  | "refund_in_progress"
  | "refunded"
  | "chargeback"
  | "unknown";

export type BillingCharge = {
  id: string;
  customerId: string;
  subscriptionId: string | null;
  status: BillingChargeStatus;
  amountCents: number;
  dueDate: string;
  method: PaymentMethod;
  /** Página de pagamento hospedada pelo provedor (dados de cartão nunca passam pelo nosso servidor). */
  checkoutUrl: string | null;
  externalReference: string | null;
  deleted: boolean;
};

export type CreateCustomerInput = {
  name: string;
  /** CPF ou CNPJ do pagador (dono do negócio), só dígitos. Enviado ao provedor, não guardado aqui. */
  document: string;
  email?: string;
  /** Id interno (ex.: business_id): permite reconciliar depois de resultado incerto. */
  externalReference: string;
};

export type CreateSubscriptionInput = {
  customerId: string;
  amountCents: number;
  method: PaymentMethod;
  /** Vencimento da primeira cobrança. */
  nextDueDate: string;
  description?: string;
  externalReference: string;
};

export type UpdateSubscriptionInput = {
  amountCents?: number;
  description?: string;
  /** true: aplica também às cobranças já geradas e pendentes. Padrão do provedor: só às futuras. */
  updatePendingCharges?: boolean;
};

export type CreateChargeInput = {
  customerId: string;
  amountCents: number;
  method: PaymentMethod;
  dueDate: string;
  description?: string;
  externalReference: string;
};

/**
 * Classes de erro:
 * - rejected / auth / not_found / rate_limited: o provedor respondeu recusando; nada foi feito.
 * - unavailable: leitura sem resposta conclusiva (seguro repetir mais tarde).
 * - uncertain: operação de escrita sem resposta conclusiva — PODE ter sido processada.
 *   Nunca repetir automaticamente; reconciliar pelo externalReference (find*) antes de qualquer nova tentativa.
 * - conflict: mais de um registro ativo com o mesmo externalReference (duplicidade a resolver manualmente).
 * - config: configuração ausente ou inconsistente; nenhuma requisição foi feita.
 */
export type BillingErrorKind =
  | "rejected"
  | "auth"
  | "not_found"
  | "rate_limited"
  | "unavailable"
  | "uncertain"
  | "conflict"
  | "config";

export class BillingError extends Error {
  readonly uncertain: boolean;

  constructor(
    message: string,
    readonly kind: BillingErrorKind,
    readonly httpStatus: number | null = null,
    /** Códigos de erro do provedor (sem descrições, que podem repetir dados enviados). */
    readonly codes: readonly string[] = [],
  ) {
    super(message);
    this.name = "BillingError";
    this.uncertain = kind === "uncertain";
  }
}

export interface BillingProvider {
  readonly name: string;

  createCustomer(input: CreateCustomerInput): Promise<BillingCustomer>;
  getCustomer(id: string): Promise<BillingCustomer>;
  /** Busca para reconciliação. Ignora removidos; mais de um ativo → BillingError "conflict". */
  findCustomerByExternalReference(externalReference: string): Promise<BillingCustomer | null>;

  createSubscription(input: CreateSubscriptionInput): Promise<BillingSubscription>;
  getSubscription(id: string): Promise<BillingSubscription>;
  findSubscriptionByExternalReference(externalReference: string): Promise<BillingSubscription | null>;
  updateSubscription(id: string, input: UpdateSubscriptionInput): Promise<BillingSubscription>;
  cancelSubscription(id: string): Promise<{ id: string; canceled: boolean }>;

  createCharge(input: CreateChargeInput): Promise<BillingCharge>;
  getCharge(id: string): Promise<BillingCharge>;
  findChargeByExternalReference(externalReference: string): Promise<BillingCharge | null>;
  /**
   * Cobranças JÁ GERADAS de uma assinatura, ordenadas por vencimento (inclui removidas, com deleted = true).
   * A próxima cobrança da recorrência pode ainda não existir: quem chama não deve presumir que está na lista.
   */
  listSubscriptionCharges(subscriptionId: string, options?: { status?: BillingChargeStatus }): Promise<BillingCharge[]>;
}
