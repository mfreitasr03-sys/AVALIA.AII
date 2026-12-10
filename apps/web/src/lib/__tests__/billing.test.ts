import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { ASAAS_PRODUCTION_URL, ASAAS_SANDBOX_URL, centsToReais, createAsaasProvider, reaisToCents } from "@/lib/billing/asaas";
import { BillingError, type BillingProvider } from "@/lib/billing/types";
import { getBillingProvider } from "@/lib/billing";
import { MissingConfigError } from "@/lib/env";

const KEY = "$aact_hmlg_CHAVE-SECRETA-DE-TESTE-123";
const DOC = "12345678000190";
const EMAIL = "dono@salao.test";

type Call = { url: string; init: RequestInit };

function mockFetch(...responses: Array<Response | Error>) {
  const calls: Call[] = [];
  const fn = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
    calls.push({ url: String(input), init: init ?? {} });
    const next = responses.shift();
    if (!next) throw new Error("resposta não configurada");
    if (next instanceof Error) throw next;
    return next;
  });
  return { fn: fn as unknown as typeof fetch, calls, count: () => fn.mock.calls.length };
}

function provider(fetchImpl: typeof fetch): BillingProvider {
  return createAsaasProvider({ apiKey: KEY, baseUrl: ASAAS_SANDBOX_URL, userAgent: "Avalia.AI/1.0", fetch: fetchImpl });
}

const json = (body: unknown, status = 200) => Response.json(body, { status });
const subscriptionDto = {
  object: "subscription",
  id: "sub_123",
  customer: "cus_1",
  status: "ACTIVE",
  value: 29.9,
  cycle: "MONTHLY",
  billingType: "UNDEFINED",
  nextDueDate: "2026-12-12",
  externalReference: "biz-1",
  deleted: false,
};
const chargeDto = {
  object: "payment",
  id: "pay_1",
  customer: "cus_1",
  subscription: null,
  status: "PENDING",
  value: 8,
  dueDate: "2026-12-06",
  billingType: "PIX",
  invoiceUrl: "https://sandbox.asaas.com/i/abc",
  externalReference: "pack-1",
  deleted: false,
};

async function errorOf(promise: Promise<unknown>): Promise<BillingError> {
  const error = await promise.then(
    () => null,
    (e: unknown) => e,
  );
  expect(error).toBeInstanceOf(BillingError);
  return error as BillingError;
}

describe("Asaas: valores", () => {
  it("converte centavos ↔ reais sem erro de arredondamento", () => {
    expect([2990, 5990, 800, 1000, 1].map(centsToReais)).toEqual([29.9, 59.9, 8, 10, 0.01]);
    expect([29.9, 59.9, 8, 10, 0.07].map(reaisToCents)).toEqual([2990, 5990, 800, 1000, 7]);
  });
});

describe("Asaas: requisições e autenticação", () => {
  it("cria cliente com access_token, User-Agent e corpo esperado; devolve só dados normalizados", async () => {
    const f = mockFetch(json({ object: "customer", id: "cus_1", name: "Salão", cpfCnpj: DOC, email: EMAIL, externalReference: "biz-1", deleted: false }));
    const customer = await provider(f.fn).createCustomer({ name: "Salão", document: DOC, email: EMAIL, externalReference: "biz-1" });
    expect(customer).toEqual({ id: "cus_1", externalReference: "biz-1", deleted: false });
    const [call] = f.calls;
    expect(call!.url).toBe("https://api-sandbox.asaas.com/v3/customers");
    expect(call!.init.method).toBe("POST");
    expect(call!.init.headers).toMatchObject({ access_token: KEY, "User-Agent": "Avalia.AI/1.0", "Content-Type": "application/json" });
    expect(JSON.parse(String(call!.init.body))).toEqual({
      name: "Salão",
      cpfCnpj: DOC,
      email: EMAIL,
      externalReference: "biz-1",
      notificationDisabled: true,
    });
  });

  it("GET sem corpo e sem Content-Type", async () => {
    const f = mockFetch(json(chargeDto));
    await provider(f.fn).getCharge("pay_1");
    expect(f.calls[0]!.url).toBe("https://api-sandbox.asaas.com/v3/payments/pay_1");
    expect(f.calls[0]!.init.method).toBe("GET");
    expect(f.calls[0]!.init.body).toBeUndefined();
    expect(f.calls[0]!.init.headers).not.toHaveProperty("Content-Type");
  });

  it("assinatura: cria, consulta, atualiza valor e cancela", async () => {
    const f = mockFetch(
      json(subscriptionDto),
      json(subscriptionDto),
      json({ ...subscriptionDto, value: 59.9 }),
      json({ id: "sub_123", deleted: true }),
    );
    const p = provider(f.fn);
    const created = await p.createSubscription({ customerId: "cus_1", amountCents: 2990, method: "any", nextDueDate: "2026-12-12", externalReference: "biz-1" });
    expect(created).toEqual({
      id: "sub_123",
      customerId: "cus_1",
      status: "active",
      amountCents: 2990,
      cycle: "monthly",
      method: "any",
      nextDueDate: "2026-12-12",
      endDate: null,
      externalReference: "biz-1",
      deleted: false,
    });
    expect(JSON.parse(String(f.calls[0]!.init.body))).toEqual({
      customer: "cus_1",
      billingType: "UNDEFINED",
      value: 29.9,
      nextDueDate: "2026-12-12",
      cycle: "MONTHLY",
      externalReference: "biz-1",
    });
    await p.getSubscription("sub_123");
    expect(f.calls[1]!.url).toBe("https://api-sandbox.asaas.com/v3/subscriptions/sub_123");

    const updated = await p.updateSubscription("sub_123", { amountCents: 5990 });
    expect(updated.amountCents).toBe(5990);
    expect(f.calls[2]!.init.method).toBe("PUT");
    expect(JSON.parse(String(f.calls[2]!.init.body))).toEqual({ value: 59.9, updatePendingPayments: false });

    expect(await p.cancelSubscription("sub_123")).toEqual({ id: "sub_123", canceled: true });
    expect(f.calls[3]!.init.method).toBe("DELETE");
  });

  it("cobrança avulsa: cria e normaliza status e link de pagamento", async () => {
    const f = mockFetch(json(chargeDto), json({ ...chargeDto, status: "CONFIRMED" }));
    const p = provider(f.fn);
    const charge = await p.createCharge({ customerId: "cus_1", amountCents: 800, method: "pix", dueDate: "2026-12-06", externalReference: "pack-1" });
    expect(charge).toEqual({
      id: "pay_1",
      customerId: "cus_1",
      subscriptionId: null,
      status: "pending",
      amountCents: 800,
      dueDate: "2026-12-06",
      paymentDate: null,
      method: "pix",
      checkoutUrl: "https://sandbox.asaas.com/i/abc",
      externalReference: "pack-1",
      deleted: false,
    });
    expect(JSON.parse(String(f.calls[0]!.init.body))).toMatchObject({ billingType: "PIX", value: 8, dueDate: "2026-12-06" });
    expect((await p.getCharge("pay_1")).status).toBe("confirmed");
  });

  it("busca por externalReference: nenhum, ignora removidos, conflito com dois ativos", async () => {
    const f = mockFetch(
      json({ object: "list", hasMore: false, data: [] }),
      json({ object: "list", hasMore: false, data: [{ ...chargeDto, id: "pay_old", deleted: true }, chargeDto] }),
      json({ object: "list", hasMore: false, data: [chargeDto, { ...chargeDto, id: "pay_2" }] }),
    );
    const p = provider(f.fn);
    expect(await p.findChargeByExternalReference("pack-1")).toBeNull();
    expect(f.calls[0]!.url).toBe("https://api-sandbox.asaas.com/v3/payments?externalReference=pack-1&limit=10");
    expect((await p.findChargeByExternalReference("pack-1"))?.id).toBe("pay_1");
    expect((await errorOf(p.findChargeByExternalReference("pack-1"))).kind).toBe("conflict");
  });
});

describe("Asaas: listSubscriptionCharges (GET /subscriptions/{id}/payments)", () => {
  const page = (data: unknown[], hasMore = false, offset = 0) => json({ object: "list", hasMore, totalCount: data.length, limit: 100, offset, data });

  it("lista vazia: a próxima cobrança pode ainda não existir", async () => {
    const f = mockFetch(page([]));
    expect(await provider(f.fn).listSubscriptionCharges("sub_123")).toEqual([]);
    expect(f.calls[0]!.url).toBe("https://api-sandbox.asaas.com/v3/subscriptions/sub_123/payments?offset=0&limit=100");
    expect(f.calls[0]!.init.method).toBe("GET");
    expect(f.calls[0]!.init.headers).toMatchObject({ access_token: KEY, "User-Agent": "Avalia.AI/1.0" });
  });

  it("uma cobrança, normalizada com a assinatura", async () => {
    const f = mockFetch(page([{ ...chargeDto, subscription: "sub_123", status: "RECEIVED", value: 29.9, billingType: "CREDIT_CARD" }]));
    expect(await provider(f.fn).listSubscriptionCharges("sub_123")).toEqual([
      {
        id: "pay_1",
        customerId: "cus_1",
        subscriptionId: "sub_123",
        status: "received",
        amountCents: 2990,
        dueDate: "2026-12-06",
        paymentDate: null,
        method: "card",
        checkoutUrl: "https://sandbox.asaas.com/i/abc",
        externalReference: "pack-1",
        deleted: false,
      },
    ]);
  });

  it("várias páginas: segue hasMore com offset e devolve ordenado por vencimento", async () => {
    const f = mockFetch(
      page([{ ...chargeDto, id: "pay_b", dueDate: "2027-02-28" }], true, 0),
      page([{ ...chargeDto, id: "pay_a", dueDate: "2027-01-31" }, { ...chargeDto, id: "pay_c", dueDate: "2027-03-31", deleted: true }], false, 100),
    );
    const charges = await provider(f.fn).listSubscriptionCharges("sub_123");
    expect(charges.map((c) => [c.id, c.dueDate, c.deleted])).toEqual([
      ["pay_a", "2027-01-31", false],
      ["pay_b", "2027-02-28", false],
      ["pay_c", "2027-03-31", true],
    ]);
    // 1ª página trouxe 1 item: o próximo offset é 0 + 1
    expect(f.calls.map((c) => new URL(c.url).searchParams.get("offset"))).toEqual(["0", "1"]);
  });

  it("página com menos itens que o limit: próximo offset = offset + itens recebidos (nada é pulado)", async () => {
    const ten = Array.from({ length: 10 }, (_, i) => ({ ...chargeDto, id: `pay_${String(i).padStart(2, "0")}`, dueDate: "2027-01-31" }));
    const f = mockFetch(page(ten, true, 0), page([{ ...chargeDto, id: "pay_10", dueDate: "2027-02-28" }], true, 10), page([{ ...chargeDto, id: "pay_11", dueDate: "2027-03-31" }], false, 11));
    const charges = await provider(f.fn).listSubscriptionCharges("sub_123");
    expect(f.calls.map((c) => new URL(c.url).searchParams.get("offset"))).toEqual(["0", "10", "11"]);
    expect(f.calls.every((c) => new URL(c.url).searchParams.get("limit") === "100")).toBe(true);
    expect(charges).toHaveLength(12);
  });

  it.each(["constructor", "toString", "__proto__", "hasOwnProperty", "valueOf"])(
    "status e billingType %s não viram função/objeto (status 'unknown', forma 'any')",
    async (value) => {
      const f = mockFetch(page([{ ...chargeDto, status: value, billingType: value }]), json({ ...chargeDto, status: value, billingType: value }), json({ ...subscriptionDto, billingType: value }));
      const p = provider(f.fn);
      const [listed] = await p.listSubscriptionCharges("sub_123");
      const single = await p.getCharge("pay_1");
      const subscription = await p.getSubscription("sub_123");
      for (const charge of [listed!, single]) {
        expect(typeof charge.status).toBe("string");
        expect(typeof charge.method).toBe("string");
        expect(charge).toMatchObject({ status: "unknown", method: "any" });
      }
      expect(subscription.method).toBe("any");
    },
  );

  it("filtro de status e status sem correspondência no Asaas", async () => {
    const f = mockFetch(page([]));
    const p = provider(f.fn);
    await p.listSubscriptionCharges("sub_123", { status: "pending" });
    expect(new URL(f.calls[0]!.url).searchParams.get("status")).toBe("PENDING");
    expect(await errorOf(p.listSubscriptionCharges("sub_123", { status: "chargeback" }))).toMatchObject({ kind: "rejected" });
    expect(f.count()).toBe(1);
  });

  it("paginação inconsistente e limite de páginas: indisponível, sem laço infinito", async () => {
    const stuck = mockFetch(page([], true));
    expect(await errorOf(provider(stuck.fn).listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "unavailable" });
    expect(stuck.count()).toBe(1);
    const endless = mockFetch(...Array.from({ length: 10 }, (_, i) => page([{ ...chargeDto, id: `pay_${i}` }], true, i * 100)));
    expect(await errorOf(provider(endless.fn).listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "unavailable" });
    expect(endless.count()).toBe(10);
  });

  it("autenticação, timeout, indisponibilidade e resposta ilegível: erros de leitura (nunca incertos)", async () => {
    const timeout = new DOMException("The operation was aborted due to timeout", "TimeoutError");
    const f = mockFetch(
      json({ errors: [{ code: "invalid_access_token", description: "x" }] }, 401),
      timeout,
      new Response("erro", { status: 503 }),
      new Response("<html>", { status: 200 }),
      new Response("Not found", { status: 404 }),
    );
    const p = provider(f.fn);
    expect(await errorOf(p.listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "auth", uncertain: false });
    expect(await errorOf(p.listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "unavailable", uncertain: false, message: "Tempo esgotado ao chamar o Asaas." });
    expect(await errorOf(p.listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "unavailable", httpStatus: 503 });
    expect(await errorOf(p.listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "unavailable" });
    expect(await errorOf(p.listSubscriptionCharges("sub_123"))).toMatchObject({ kind: "not_found" });
  });

  it("id de assinatura inválido é recusado sem chamar o Asaas", async () => {
    const f = mockFetch();
    expect(await errorOf(provider(f.fn).listSubscriptionCharges("../payments"))).toMatchObject({ kind: "rejected" });
    expect(f.count()).toBe(0);
  });
});

describe("Asaas: cancelamento local (C4b-2, E7) — endDate, delete/restore de cobrança, paymentDate", () => {
  it("updateSubscription só com endDate: PUT válido (o refine aceita só endDate); leitura devolve endDate", async () => {
    const f = mockFetch(json({ ...subscriptionDto, endDate: "2027-01-17" }));
    const p = provider(f.fn);
    const updated = await p.updateSubscription("sub_123", { endDate: "2027-01-17" });
    expect(updated.endDate).toBe("2027-01-17");
    expect(f.calls[0]!.init.method).toBe("PUT");
    expect(JSON.parse(String(f.calls[0]!.init.body))).toEqual({ updatePendingPayments: false, endDate: "2027-01-17" });
  });

  it("updateSubscription com endDate null: limpa o fim (null vai no corpo, não some)", async () => {
    const f = mockFetch(json(subscriptionDto));
    const p = provider(f.fn);
    const updated = await p.updateSubscription("sub_123", { endDate: null });
    expect(updated.endDate).toBeNull();
    expect(JSON.parse(String(f.calls[0]!.init.body))).toEqual({ updatePendingPayments: false, endDate: null });
  });

  it("updateSubscription sem nada para atualizar é recusado antes de qualquer requisição", async () => {
    const f = mockFetch(json(subscriptionDto));
    const p = provider(f.fn);
    await expect(p.updateSubscription("sub_123", {})).rejects.toBeInstanceOf(BillingError);
    expect(f.count()).toBe(0);
  });

  it("deleteCharge: DELETE /payments/{id}; restoreCharge: POST /payments/{id}/restore com paymentDate", async () => {
    const f = mockFetch(
      json({ id: "pay_1", deleted: true }),
      json({ ...chargeDto, status: "OVERDUE", paymentDate: null, deleted: false }),
    );
    const p = provider(f.fn);
    expect(await p.deleteCharge("pay_1")).toEqual({ id: "pay_1", deleted: true });
    expect(f.calls[0]!.init.method).toBe("DELETE");
    expect(f.calls[0]!.url).toBe("https://api-sandbox.asaas.com/v3/payments/pay_1");
    const restored = await p.restoreCharge("pay_1");
    expect(restored.status).toBe("overdue");
    expect(restored.paymentDate).toBeNull();
    expect(restored.deleted).toBe(false);
    expect(f.calls[1]!.init.method).toBe("POST");
    expect(f.calls[1]!.url).toBe("https://api-sandbox.asaas.com/v3/payments/pay_1/restore");
  });

  it("getCharge mapeia paymentDate quando a cobrança já foi paga", async () => {
    const f = mockFetch(json({ ...chargeDto, status: "RECEIVED", paymentDate: "2026-12-06" }));
    const p = provider(f.fn);
    expect((await p.getCharge("pay_1")).paymentDate).toBe("2026-12-06");
  });
});

describe("Asaas: erros — recusa confirmada x resultado incerto", () => {
  it("4xx com códigos do provedor: recusa confirmada", async () => {
    const f = mockFetch(json({ errors: [{ code: "invalid_customer", description: `Cliente ${DOC} inválido` }] }, 400));
    const error = await errorOf(provider(f.fn).createCharge({ customerId: "cus_x", amountCents: 800, method: "pix", dueDate: "2026-12-06", externalReference: "pack-1" }));
    expect(error).toMatchObject({ kind: "rejected", uncertain: false, httpStatus: 400, codes: ["invalid_customer"] });
  });

  it("401 autenticação, 404 não encontrado e 429 limite: confirmados", async () => {
    const f = mockFetch(
      json({ errors: [{ code: "invalid_access_token", description: "x" }] }, 401),
      new Response("Not found", { status: 404 }),
      new Response("Too many", { status: 429 }),
    );
    const p = provider(f.fn);
    expect(await errorOf(p.getCustomer("cus_1"))).toMatchObject({ kind: "auth", uncertain: false, codes: ["invalid_access_token"] });
    expect(await errorOf(p.getCustomer("cus_1"))).toMatchObject({ kind: "not_found", uncertain: false });
    expect(await errorOf(p.createCharge({ customerId: "cus_1", amountCents: 800, method: "pix", dueDate: "2026-12-06", externalReference: "p" }))).toMatchObject({
      kind: "rate_limited",
      uncertain: false,
    });
  });

  it("5xx: incerto em escrita, indisponível em leitura", async () => {
    const f = mockFetch(new Response("erro", { status: 502 }), new Response("erro", { status: 503 }));
    const p = provider(f.fn);
    expect(await errorOf(p.createSubscription({ customerId: "cus_1", amountCents: 2990, method: "card", nextDueDate: "2026-12-12", externalReference: "biz-1" }))).toMatchObject({
      kind: "uncertain",
      uncertain: true,
      httpStatus: 502,
    });
    expect(await errorOf(p.getSubscription("sub_1"))).toMatchObject({ kind: "unavailable", uncertain: false, httpStatus: 503 });
  });

  it("falha de rede e timeout em escrita: incerto, sem repetir a requisição", async () => {
    const timeout = new DOMException("The operation was aborted due to timeout", "TimeoutError");
    const f = mockFetch(new TypeError("fetch failed"), timeout);
    const p = provider(f.fn);
    const input = { customerId: "cus_1", amountCents: 800, method: "pix" as const, dueDate: "2026-12-06", externalReference: "pack-1" };
    expect(await errorOf(p.createCharge(input))).toMatchObject({ kind: "uncertain", httpStatus: null, message: "Falha de rede ao chamar o Asaas." });
    expect(await errorOf(p.cancelSubscription("sub_1"))).toMatchObject({ kind: "uncertain", message: "Tempo esgotado ao chamar o Asaas." });
    expect(f.count()).toBe(2); // uma chamada por operação: nenhuma repetição automática
  });

  it("resposta 2xx ilegível ou fora do formato: incerto em escrita, indisponível em leitura", async () => {
    const f = mockFetch(new Response("<html>ok</html>", { status: 200 }), json({ object: "payment" }), json({ id: 1 }));
    const p = provider(f.fn);
    const input = { customerId: "cus_1", amountCents: 800, method: "pix" as const, dueDate: "2026-12-06", externalReference: "pack-1" };
    expect(await errorOf(p.createCharge(input))).toMatchObject({ kind: "uncertain" });
    expect(await errorOf(p.createCharge(input))).toMatchObject({ kind: "uncertain" });
    expect(await errorOf(p.getCustomer("cus_1"))).toMatchObject({ kind: "unavailable" });
  });

  it("entrada inválida é recusada antes de chamar o provedor", async () => {
    const f = mockFetch();
    const p = provider(f.fn);
    expect(await errorOf(p.createCustomer({ name: "X", document: "123", externalReference: "biz" }))).toMatchObject({ kind: "rejected" });
    expect(await errorOf(p.createCharge({ customerId: "cus_1", amountCents: 0, method: "pix", dueDate: "06/12/2026", externalReference: "p" }))).toMatchObject({
      kind: "rejected",
    });
    expect(await errorOf(p.getCharge("../customers"))).toMatchObject({ kind: "rejected" });
    expect(f.count()).toBe(0);
  });
});

describe("Asaas: configuração", () => {
  const saved = { ...process.env };
  afterEach(() => {
    process.env = { ...saved };
  });

  it("sem ASAAS_API_KEY: MissingConfigError e nenhuma requisição", () => {
    delete process.env.ASAAS_API_KEY;
    const f = mockFetch();
    expect(() => getBillingProvider({ fetch: f.fn })).toThrow(MissingConfigError);
    expect(f.count()).toBe(0);
  });

  it("com variáveis: usa sandbox por padrão e o User-Agent configurado", async () => {
    process.env.ASAAS_API_KEY = KEY;
    delete process.env.ASAAS_BASE_URL;
    process.env.ASAAS_USER_AGENT = "AvaliaAi-Homolog/1.0";
    const f = mockFetch(json(chargeDto));
    await getBillingProvider({ fetch: f.fn }).getCharge("pay_1");
    expect(f.calls[0]!.url.startsWith(ASAAS_SANDBOX_URL)).toBe(true);
    expect(f.calls[0]!.init.headers).toMatchObject({ "User-Agent": "AvaliaAi-Homolog/1.0" });
  });

  it("chave e ambiente trocados são recusados", () => {
    expect(() => createAsaasProvider({ apiKey: KEY, baseUrl: ASAAS_PRODUCTION_URL, userAgent: "x" })).toThrow(/ambientes diferentes/);
    expect(() => createAsaasProvider({ apiKey: "$aact_prod_x", baseUrl: ASAAS_SANDBOX_URL, userAgent: "x" })).toThrow(/ambientes diferentes/);
    expect(() => createAsaasProvider({ apiKey: "", baseUrl: ASAAS_SANDBOX_URL, userAgent: "x" })).toThrow(/ASAAS_API_KEY/);
  });
});

describe("Asaas: nada sensível em erros ou logs", () => {
  const logs: string[] = [];
  beforeEach(() => {
    logs.length = 0;
    for (const level of ["log", "info", "warn", "error", "debug"] as const) {
      vi.spyOn(console, level).mockImplementation((...args: unknown[]) => {
        logs.push(args.map((a) => (a instanceof Error ? `${a.message} ${a.stack}` : JSON.stringify(a))).join(" "));
      });
    }
  });
  afterEach(() => vi.restoreAllMocks());

  it("token, documento e e-mail não aparecem em mensagens, propriedades nem logs", async () => {
    const echo = json({ errors: [{ code: "invalid_cpfCnpj", description: `O CPF/CNPJ ${DOC} de ${EMAIL} é inválido. Token ${KEY}` }] }, 400);
    const f = mockFetch(echo, new TypeError(`fetch failed for ${KEY}`), new Response(`erro ${KEY} ${DOC}`, { status: 500 }), new Response(`<html>${KEY}</html>`, { status: 200 }));
    const p = provider(f.fn);
    const input = { name: "Salão", document: DOC, email: EMAIL, externalReference: "biz-1" };
    const errors = [
      await errorOf(p.createCustomer(input)),
      await errorOf(p.createCustomer(input)),
      await errorOf(p.createCustomer(input)),
      await errorOf(p.createCustomer(input)),
    ];
    for (const error of errors) {
      const dump = `${error.message} ${String(error)} ${JSON.stringify(error)} ${JSON.stringify(Object.entries(error))}`;
      expect(dump).not.toContain(KEY);
      expect(dump).not.toContain("CHAVE-SECRETA");
      expect(dump).not.toContain(DOC);
      expect(dump).not.toContain(EMAIL);
    }
    expect(errors[0]!.codes).toEqual(["invalid_cpfCnpj"]);
    expect(logs.join("\n")).not.toContain("CHAVE-SECRETA");
    expect(logs.join("\n")).not.toContain(DOC);
  });
});
