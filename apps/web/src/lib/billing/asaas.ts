// Implementação Asaas do contrato de cobrança (API v3).
// Docs: https://docs.asaas.com — autenticação pelo cabeçalho `access_token`; User-Agent obrigatório
// para contas criadas a partir de 13/06/2024.
//
// Idempotência: a API do Asaas não oferece chave de idempotência. A orientação oficial é tratar
// timeout como resultado inconclusivo, consultar antes de repetir e manter o mesmo externalReference.
// Por isso este cliente NUNCA repete requisições: escrita sem resposta conclusiva vira BillingError
// "uncertain", e quem chama reconcilia com find*ByExternalReference.

import { z } from "zod";
import {
  BillingError,
  type BillingCharge,
  type BillingChargeStatus,
  type BillingCustomer,
  type BillingProvider,
  type BillingSubscription,
  type CreateChargeInput,
  type CreateCustomerInput,
  type CreateSubscriptionInput,
  type PaymentMethod,
  type UpdateSubscriptionInput,
} from "./types";

export const ASAAS_SANDBOX_URL = "https://api-sandbox.asaas.com/v3";
export const ASAAS_PRODUCTION_URL = "https://api.asaas.com/v3";

export type AsaasConfig = {
  apiKey: string;
  baseUrl: string;
  userAgent: string;
  fetch?: typeof fetch;
  timeoutMs?: number;
};

// ---------------------------------------------------------------------------
// Conversões
// ---------------------------------------------------------------------------

const METHOD_TO_ASAAS = { pix: "PIX", card: "CREDIT_CARD", boleto: "BOLETO", any: "UNDEFINED" } as const;
const METHOD_FROM_ASAAS: Record<string, PaymentMethod> = { PIX: "pix", CREDIT_CARD: "card", BOLETO: "boleto", UNDEFINED: "any" };

const CHARGE_STATUS: Record<string, BillingChargeStatus> = {
  PENDING: "pending",
  AWAITING_RISK_ANALYSIS: "pending",
  CONFIRMED: "confirmed",
  RECEIVED: "received",
  RECEIVED_IN_CASH: "received",
  OVERDUE: "overdue",
  REFUND_REQUESTED: "refund_in_progress",
  REFUND_IN_PROGRESS: "refund_in_progress",
  REFUNDED: "refunded",
  CHARGEBACK_REQUESTED: "chargeback",
  CHARGEBACK_DISPUTE: "chargeback",
  AWAITING_CHARGEBACK_REVERSAL: "chargeback",
};

/**
 * Valor de um mapa só se a chave for PRÓPRIA do objeto. Sem isso, chaves vindas do provedor como
 * "constructor", "toString" ou "__proto__" devolveriam funções/objetos herdados de Object.prototype.
 */
export function ownValue<V>(map: Readonly<Record<string, V>>, key: string): V | undefined {
  return Object.hasOwn(map, key) ? map[key] : undefined;
}

/** Centavos → reais com 2 casas, sem erro de ponto flutuante (2990 → 29.9). */
export function centsToReais(cents: number): number {
  return Number((cents / 100).toFixed(2));
}
export function reaisToCents(value: number): number {
  return Math.round(value * 100);
}

// ---------------------------------------------------------------------------
// Validação de entrada e de resposta
// ---------------------------------------------------------------------------

const isoDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "data deve ser YYYY-MM-DD");
const cents = z.number().int().positive();
const ref = z.string().trim().min(1).max(255);
const providerId = z.string().trim().min(1).max(100).regex(/^[A-Za-z0-9_-]+$/);

const customerInput = z.object({
  name: z.string().trim().min(1).max(255),
  document: z.string().regex(/^(\d{11}|\d{14})$/, "CPF/CNPJ com 11 ou 14 dígitos"),
  email: z.string().email().optional(),
  externalReference: ref,
});
const subscriptionInput = z.object({
  customerId: providerId,
  amountCents: cents,
  method: z.enum(["pix", "card", "boleto", "any"]),
  nextDueDate: isoDate,
  description: z.string().max(500).optional(),
  externalReference: ref,
});
const subscriptionUpdate = z
  .object({
    amountCents: cents.optional(),
    description: z.string().max(500).optional(),
    updatePendingCharges: z.boolean().optional(),
    endDate: isoDate.nullable().optional(),
  })
  .refine(
    (v) => v.amountCents !== undefined || v.description !== undefined || v.endDate !== undefined,
    "nada para atualizar",
  );
const chargeInput = z.object({
  customerId: providerId,
  amountCents: cents,
  method: z.enum(["pix", "card", "boleto", "any"]),
  dueDate: isoDate,
  description: z.string().max(500).optional(),
  externalReference: ref,
});

const customerDto = z.object({
  id: z.string().min(1),
  externalReference: z.string().nullish(),
  deleted: z.boolean().nullish(),
});
const subscriptionDto = z.object({
  id: z.string().min(1),
  customer: z.string().min(1),
  status: z.enum(["ACTIVE", "INACTIVE", "EXPIRED"]),
  value: z.number(),
  cycle: z.string(),
  billingType: z.string(),
  nextDueDate: isoDate,
  endDate: isoDate.nullish(),
  externalReference: z.string().nullish(),
  deleted: z.boolean().nullish(),
});
const chargeDto = z.object({
  id: z.string().min(1),
  customer: z.string().min(1),
  subscription: z.string().nullish(),
  status: z.string(),
  value: z.number(),
  dueDate: isoDate,
  paymentDate: isoDate.nullish(),
  billingType: z.string(),
  invoiceUrl: z.string().url().nullish(),
  externalReference: z.string().nullish(),
  deleted: z.boolean().nullish(),
});
const listOf = <T extends z.ZodType>(item: T) => z.object({ data: z.array(item) });
const pageOf = <T extends z.ZodType>(item: T) => z.object({ hasMore: z.boolean(), data: z.array(item) });

/** Paginação de GET /subscriptions/{id}/payments: 100 por página, no máximo 10 páginas (1.000 cobranças). */
export const SUBSCRIPTION_CHARGES_PAGE_SIZE = 100;
export const SUBSCRIPTION_CHARGES_MAX_PAGES = 10;

/** Status normalizado → status do Asaas para o filtro `status` (só os que têm correspondência única). */
const STATUS_FILTER: Partial<Record<BillingChargeStatus, string>> = {
  pending: "PENDING",
  confirmed: "CONFIRMED",
  received: "RECEIVED",
  overdue: "OVERDUE",
  refunded: "REFUNDED",
};
const deleteDto = z.object({ id: z.string().min(1), deleted: z.boolean() });
const errorBody = z.object({ errors: z.array(z.object({ code: z.string() })).min(1) });

function toCustomer(d: z.infer<typeof customerDto>): BillingCustomer {
  return { id: d.id, externalReference: d.externalReference ?? null, deleted: d.deleted ?? false };
}
function toSubscription(d: z.infer<typeof subscriptionDto>): BillingSubscription {
  if (d.cycle !== "MONTHLY") throw new BillingError(`Ciclo de assinatura não suportado: ${d.cycle}.`, "rejected");
  return {
    id: d.id,
    customerId: d.customer,
    status: d.status === "ACTIVE" ? "active" : d.status === "INACTIVE" ? "inactive" : "expired",
    amountCents: reaisToCents(d.value),
    cycle: "monthly",
    method: ownValue(METHOD_FROM_ASAAS, d.billingType) ?? "any",
    nextDueDate: d.nextDueDate,
    endDate: d.endDate ?? null,
    externalReference: d.externalReference ?? null,
    deleted: d.deleted ?? false,
  };
}
function toCharge(d: z.infer<typeof chargeDto>): BillingCharge {
  return {
    id: d.id,
    customerId: d.customer,
    subscriptionId: d.subscription ?? null,
    status: ownValue(CHARGE_STATUS, d.status) ?? "unknown",
    amountCents: reaisToCents(d.value),
    dueDate: d.dueDate,
    paymentDate: d.paymentDate ?? null,
    method: ownValue(METHOD_FROM_ASAAS, d.billingType) ?? "any",
    checkoutUrl: d.invoiceUrl ?? null,
    externalReference: d.externalReference ?? null,
    deleted: d.deleted ?? false,
  };
}

function invalidInput(error: z.ZodError): BillingError {
  const fields = [...new Set(error.issues.map((i) => i.path.join(".") || "(entrada)"))].join(", ");
  return new BillingError(`Dados inválidos para o provedor de pagamento: ${fields}.`, "rejected");
}

function parseInput<T>(schema: z.ZodType<T>, input: unknown): T {
  const parsed = schema.safeParse(input);
  if (!parsed.success) throw invalidInput(parsed.error);
  return parsed.data;
}

/** Recusa configuração com chave e ambiente trocados (prefixos documentados pelo Asaas). */
export function checkAsaasEnvironment(apiKey: string, baseUrl: string): void {
  const url = baseUrl.replace(/\/+$/, "");
  const sandboxKey = apiKey.startsWith("$aact_hmlg_");
  const productionKey = apiKey.startsWith("$aact_prod_");
  if ((sandboxKey && url === ASAAS_PRODUCTION_URL) || (productionKey && url === ASAAS_SANDBOX_URL)) {
    throw new BillingError("Chave do Asaas e ASAAS_BASE_URL são de ambientes diferentes.", "config");
  }
}

// ---------------------------------------------------------------------------
// Cliente
// ---------------------------------------------------------------------------

type Method = "GET" | "POST" | "PUT" | "DELETE";

export function createAsaasProvider(config: AsaasConfig): BillingProvider {
  if (!config.apiKey) throw new BillingError("Configuração do servidor incompleta: defina ASAAS_API_KEY.", "config");
  if (!config.userAgent) throw new BillingError("Configuração do servidor incompleta: defina ASAAS_USER_AGENT.", "config");
  checkAsaasEnvironment(config.apiKey, config.baseUrl);
  const doFetch = config.fetch ?? fetch;
  const base = config.baseUrl.replace(/\/+$/, "");

  async function request<T>(method: Method, path: string, schema: z.ZodType<T>, body?: unknown): Promise<T> {
    const writes = method !== "GET";
    // Sem resposta conclusiva: escrita pode ter sido processada (incerto); leitura só está indisponível.
    const inconclusive = (message: string, status: number | null) =>
      new BillingError(message, writes ? "uncertain" : "unavailable", status);

    let response: Response;
    try {
      response = await doFetch(`${base}${path}`, {
        method,
        headers: {
          access_token: config.apiKey,
          "User-Agent": config.userAgent,
          ...(body === undefined ? {} : { "Content-Type": "application/json" }),
        },
        body: body === undefined ? undefined : JSON.stringify(body),
        signal: AbortSignal.timeout(config.timeoutMs ?? 15_000),
        cache: "no-store",
      });
    } catch (error) {
      const timeout = error instanceof Error && (error.name === "TimeoutError" || error.name === "AbortError");
      // Mensagem própria: o erro original pode carregar a URL; nunca os cabeçalhos.
      throw inconclusive(timeout ? "Tempo esgotado ao chamar o Asaas." : "Falha de rede ao chamar o Asaas.", null);
    }

    let text: string;
    try {
      text = await response.text();
    } catch {
      throw inconclusive(`Resposta do Asaas interrompida (HTTP ${response.status}).`, response.status);
    }

    if (!response.ok) {
      const codes = parseErrorCodes(text);
      const suffix = codes.length > 0 ? ` (${codes.join(", ")})` : "";
      if (response.status >= 500) throw inconclusive(`Asaas indisponível (HTTP ${response.status}).`, response.status);
      if (response.status === 401 || response.status === 403) {
        throw new BillingError(`Asaas recusou a autenticação (HTTP ${response.status})${suffix}.`, "auth", response.status, codes);
      }
      if (response.status === 404) throw new BillingError("Registro não encontrado no Asaas.", "not_found", 404, codes);
      if (response.status === 429) throw new BillingError("Limite de requisições do Asaas atingido.", "rate_limited", 429, codes);
      throw new BillingError(`Asaas recusou a requisição (HTTP ${response.status})${suffix}.`, "rejected", response.status, codes);
    }

    let json: unknown;
    try {
      json = JSON.parse(text);
    } catch {
      throw inconclusive(`Resposta ilegível do Asaas (HTTP ${response.status}).`, response.status);
    }
    const parsed = schema.safeParse(json);
    if (!parsed.success) throw inconclusive(`Resposta inesperada do Asaas (HTTP ${response.status}).`, response.status);
    return parsed.data;
  }

  const idPath = (id: string) => encodeURIComponent(parseInput(providerId, id));

  async function findOne<D, R extends { deleted: boolean }>(
    path: string,
    externalReference: string,
    dto: z.ZodType<D>,
    map: (d: D) => R,
  ): Promise<R | null> {
    const query = new URLSearchParams({ externalReference: parseInput(ref, externalReference), limit: "10" });
    const list = await request("GET", `${path}?${query}`, listOf(dto));
    const active = list.data.map(map).filter((item) => !item.deleted);
    if (active.length > 1) {
      throw new BillingError(`Mais de um registro ativo no Asaas com o mesmo externalReference (${path}).`, "conflict");
    }
    return active[0] ?? null;
  }

  return {
    name: "asaas",

    async createCustomer(input: CreateCustomerInput) {
      const data = parseInput(customerInput, input);
      const dto = await request("POST", "/customers", customerDto, {
        name: data.name,
        cpfCnpj: data.document,
        email: data.email,
        externalReference: data.externalReference,
        notificationDisabled: true, // avisos ao cliente são do Avalia.AI, não do Asaas
      });
      return toCustomer(dto);
    },
    async getCustomer(id) {
      return toCustomer(await request("GET", `/customers/${idPath(id)}`, customerDto));
    },
    findCustomerByExternalReference(externalReference) {
      return findOne("/customers", externalReference, customerDto, toCustomer);
    },

    async createSubscription(input: CreateSubscriptionInput) {
      const data = parseInput(subscriptionInput, input);
      const dto = await request("POST", "/subscriptions", subscriptionDto, {
        customer: data.customerId,
        billingType: METHOD_TO_ASAAS[data.method],
        value: centsToReais(data.amountCents),
        nextDueDate: data.nextDueDate,
        cycle: "MONTHLY",
        description: data.description,
        externalReference: data.externalReference,
      });
      return toSubscription(dto);
    },
    async getSubscription(id) {
      return toSubscription(await request("GET", `/subscriptions/${idPath(id)}`, subscriptionDto));
    },
    findSubscriptionByExternalReference(externalReference) {
      return findOne("/subscriptions", externalReference, subscriptionDto, toSubscription);
    },
    // PUT /subscriptions/{id}. Atenção (docs oficiais do Asaas):
    // - `value` NÃO aparece na especificação formal do corpo do PUT (só na resposta), embora o texto da
    //   documentação mencione a alteração de valor. Comportamento a confirmar.
    // - Em assinatura com cartão de crédito, alterar o valor (ou o vencimento) exige tokenização habilitada;
    //   sem ela, a recusa chega como BillingError "rejected" e nada muda.
    // - updatePendingPayments=false (padrão): a mudança vale só para as próximas cobranças.
    // Pré-requisito da etapa C4 (upgrade/downgrade): validar a alteração de valor no sandbox.
    async updateSubscription(id, input: UpdateSubscriptionInput) {
      const data = parseInput(subscriptionUpdate, input);
      const dto = await request("PUT", `/subscriptions/${idPath(id)}`, subscriptionDto, {
        value: data.amountCents === undefined ? undefined : centsToReais(data.amountCents),
        description: data.description,
        updatePendingPayments: data.updatePendingCharges ?? false,
        // endDate (C4b-3): null limpa o fim e retoma a geração; ausente não toca o fim.
        endDate: data.endDate === undefined ? undefined : data.endDate,
      });
      return toSubscription(dto);
    },
    // DELETE /subscriptions/{id}: encerra a recorrência IMEDIATAMENTE (não é "cancelar no fim do ciclo").
    // A documentação do Asaas diverge sobre cobranças pendentes/vencidas: a referência do endpoint diz que
    // são removidas junto; o FAQ diz que as já existentes seguem seu fluxo. Não presumir nenhum dos dois.
    // Cancelamento no fim do ciclo é responsabilidade da aplicação (etapa C4): chamar este método só no
    // momento adequado (fim do período pago).
    async cancelSubscription(id) {
      const dto = await request("DELETE", `/subscriptions/${idPath(id)}`, deleteDto);
      return { id: dto.id, canceled: dto.deleted };
    },

    async createCharge(input: CreateChargeInput) {
      const data = parseInput(chargeInput, input);
      const dto = await request("POST", "/payments", chargeDto, {
        customer: data.customerId,
        billingType: METHOD_TO_ASAAS[data.method],
        value: centsToReais(data.amountCents),
        dueDate: data.dueDate,
        description: data.description,
        externalReference: data.externalReference,
      });
      return toCharge(dto);
    },
    async getCharge(id) {
      return toCharge(await request("GET", `/payments/${idPath(id)}`, chargeDto));
    },
    findChargeByExternalReference(externalReference) {
      return findOne("/payments", externalReference, chargeDto, toCharge);
    },
    // DELETE /payments/{id}: remove a cobrança. Paga → 400 invalid_action (o Asaas recusa).
    // Sem chamador nesta etapa (a remoção de cobranças futuras é a C4b-3, E8).
    async deleteCharge(id) {
      const dto = await request("DELETE", `/payments/${idPath(id)}`, deleteDto);
      return { id: dto.id, deleted: dto.deleted };
    },
    // POST /payments/{id}/restore: restaura a cobrança removida (D10/D11: preserva o status,
    // não reativa a assinatura). Sem chamador nesta etapa (E8, se precisar reverter uma remoção).
    async restoreCharge(id) {
      return toCharge(await request("POST", `/payments/${idPath(id)}/restore`, chargeDto));
    },
    // GET /subscriptions/{id}/payments — só cobranças já geradas (o Asaas gera as recorrentes com
    // antecedência, mas a próxima pode ainda não existir). A listagem EXCLUI as removidas (D1,
    // homologação E6): ausência aqui não prova remoção — usar getCharge ou PAYMENT_DELETED.
    // A resposta é paginada (hasMore); a documentação do endpoint não lista offset/limit na
    // requisição, então eles seguem a convenção das demais listagens do Asaas — confirmar no
    // sandbox. Só leitura: falhas são "unavailable", nunca "uncertain".
    async listSubscriptionCharges(subscriptionId, options = {}) {
      const id = idPath(subscriptionId);
      let status: string | undefined;
      if (options.status !== undefined) {
        status = STATUS_FILTER[options.status];
        if (!status) throw new BillingError(`Filtro de status não suportado: ${options.status}.`, "rejected");
      }
      const charges: BillingCharge[] = [];
      // Próximo offset = offset atual + itens recebidos: não presume que o Asaas devolve sempre `limit` itens.
      let offset = 0;
      for (let page = 0; page < SUBSCRIPTION_CHARGES_MAX_PAGES; page += 1) {
        const query = new URLSearchParams({
          offset: String(offset),
          limit: String(SUBSCRIPTION_CHARGES_PAGE_SIZE),
        });
        if (status) query.set("status", status);
        const result = await request("GET", `/subscriptions/${id}/payments?${query}`, pageOf(chargeDto));
        charges.push(...result.data.map(toCharge));
        if (!result.hasMore) {
          return charges.sort((a, b) => a.dueDate.localeCompare(b.dueDate) || a.id.localeCompare(b.id));
        }
        if (result.data.length === 0) {
          throw new BillingError("Paginação inconsistente do Asaas (hasMore sem itens).", "unavailable");
        }
        offset += result.data.length;
      }
      throw new BillingError(
        `Assinatura com mais de ${SUBSCRIPTION_CHARGES_MAX_PAGES * SUBSCRIPTION_CHARGES_PAGE_SIZE} cobranças: listagem interrompida.`,
        "unavailable",
      );
    },
  };
}

function parseErrorCodes(text: string): string[] {
  try {
    const parsed = errorBody.safeParse(JSON.parse(text));
    return parsed.success ? parsed.data.errors.map((e) => e.code).slice(0, 5) : [];
  } catch {
    return [];
  }
}
