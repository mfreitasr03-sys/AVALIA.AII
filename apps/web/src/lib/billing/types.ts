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
  /**
   * Fim da recorrência (YYYY-MM-DD, C4b-2/C4b-3): o Asaas não gera cobranças com vencimento
   * após esta data. null = sem fim definido. A E6 provou que o lote noturno marca EXPIRED a
   * assinatura com endDate anterior ao próximo vencimento (D13) — EXPIRED não significa que
   * não há cobrança pendente; reler as cobranças em vez de presumir pelo status.
   */
  endDate: string | null;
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
  /** Data em que a cobrança foi paga (YYYY-MM-DD); null quando ainda não paga. */
  paymentDate: string | null;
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
  /**
   * Fim da recorrência (YYYY-MM-DD, C4b-3): o Asaas não gera cobranças com vencimento após
   * esta data; as já geradas e pendentes são preservadas. Para cancelar no fim do ciclo pago,
   * o fim é o dia anterior ao vencimento da próxima cobrança (cancel_at − 1 dia, E6 H1/H2).
   * null limpa o fim e retoma a geração (E6 H3). Só o fim, sem valor nem descrição, é uma
   * atualização válida.
   */
  endDate?: string | null;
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
   * Remove uma cobrança (DELETE /payments/{id}). Cobrança paga → o provedor recusa (400).
   * A remoção não apaga o registro local: o evento PAYMENT_DELETED (ou um GET por id) é a
   * fonte confiável da remoção (D1) — a listagem abaixo nunca a traria.
   */
  deleteCharge(id: string): Promise<{ id: string; deleted: boolean }>;
  /**
   * Restaura uma cobrança removida (POST /payments/{id}/restore). O restore desfaz o deleted
   * e preserva o status (D11): vencida volta vencida, vigente volta pendente. Não reativa a
   * assinatura removida (D10) — reler a assinatura em vez de presumir.
   */
  restoreCharge(id: string): Promise<BillingCharge>;
  /**
   * Cobranças JÁ GERADAS de uma assinatura, ordenadas por vencimento. A listagem EXCLUI as
   * removidas (D1, homologação E6) — uma cobrança ausente daqui pode estar removida ou ainda
   * não gerada; quem precisa distinguir usa getCharge (por id) ou o evento PAYMENT_DELETED.
   * A próxima cobrança da recorrência pode ainda não existir: quem chama não deve presumir que está na lista.
   */
  listSubscriptionCharges(subscriptionId: string, options?: { status?: BillingChargeStatus }): Promise<BillingCharge[]>;
}
