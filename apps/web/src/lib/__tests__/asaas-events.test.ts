import { describe, expect, it } from "vitest";
import { IRRELEVANT_ASAAS_EVENTS, normalizeAsaasEvent, type NormalizedAsaasEvent } from "@/lib/billing/asaas-events";

// Corpo no formato do webhook do Asaas, com os dados pessoais que ele traz (e que não podem sair daqui).
function body(event: string, billingType = "PIX", payment: Record<string, unknown> = {}) {
  return {
    id: `evt_${event}_${billingType}`,
    event,
    dateCreated: "2027-01-31 10:15:00",
    account: { id: "acc_1", ownerId: "own_1" },
    payment: {
      object: "payment",
      id: "pay_123",
      dateCreated: "2027-01-01",
      customer: "cus_9",
      subscription: "sub_7",
      dueDate: "2027-01-31",
      originalDueDate: "2027-01-31",
      value: 29.9,
      netValue: 28.41,
      billingType,
      status: "RECEIVED",
      description: "Avalia.AI Essencial — Salão da Ana",
      externalReference: "biz-1",
      invoiceUrl: "https://sandbox.asaas.com/i/abc",
      creditCard: { creditCardNumber: "4444", creditCardBrand: "VISA", creditCardToken: "tok_SECRETO" },
      pixTransaction: { endToEndId: "E123", payer: { name: "Ana Souza", cpfCnpj: "12345678909" } },
      customerName: "Ana Souza",
      email: "ana@salao.test",
      cpfCnpj: "12345678909",
      ...payment,
    },
  };
}

function ok(input: unknown): NormalizedAsaasEvent {
  const result = normalizeAsaasEvent(input);
  if (!result.ok) throw new Error(`esperava ok: ${result.issues.join(", ")}`);
  return result.event;
}

describe("normalizeAsaasEvent: concessão por forma de pagamento", () => {
  it("cartão: PAYMENT_CONFIRMED concede", () => {
    expect(ok(body("PAYMENT_CONFIRMED", "CREDIT_CARD"))).toMatchObject({ kind: "financial", action: "confirmed" });
  });

  it("cartão confirmado e recebido depois: mesma ação e mesma cobrança (o banco deduplica pelo id do pagamento)", () => {
    const confirmed = ok(body("PAYMENT_CONFIRMED", "CREDIT_CARD"));
    const received = ok(body("PAYMENT_RECEIVED", "CREDIT_CARD"));
    expect(received).toMatchObject({ kind: "financial", action: "confirmed" });
    if (confirmed.kind !== "financial" || received.kind !== "financial") throw new Error("tipo");
    expect(received.charge).toEqual(confirmed.charge);
    expect(received.eventId).not.toBe(confirmed.eventId);
  });

  it.each(["PIX", "BOLETO"])("%s: PAYMENT_CONFIRMED só registra; PAYMENT_RECEIVED concede (antes e depois)", (method) => {
    expect(ok(body("PAYMENT_CONFIRMED", method))).toMatchObject({ kind: "recorded", reason: "awaiting_receipt" });
    expect(ok(body("PAYMENT_RECEIVED", method))).toMatchObject({ kind: "financial", action: "confirmed" });
    // recebido sem CONFIRMED antes (ordem trocada ou evento perdido) também concede
    expect(ok({ ...body("PAYMENT_RECEIVED", method), id: "evt_sozinho" })).toMatchObject({ kind: "financial", action: "confirmed" });
  });

  it("forma de pagamento que o Avalia.AI não vende vai para conciliação, sem conceder", () => {
    expect(ok(body("PAYMENT_RECEIVED", "DEBIT_CARD"))).toMatchObject({ kind: "reconcile", reason: "unsupported_method" });
    expect(ok(body("PAYMENT_CONFIRMED", "TRANSFER"))).toMatchObject({ kind: "reconcile", reason: "unsupported_method" });
    expect(ok(body("PAYMENT_RECEIVED", "UNDEFINED"))).toMatchObject({ kind: "reconcile", reason: "unsupported_method" });
  });
});

describe("normalizeAsaasEvent: demais eventos relevantes", () => {
  it.each([
    ["PAYMENT_OVERDUE", "overdue"],
    ["PAYMENT_REFUNDED", "refunded"],
    ["PAYMENT_DELETED", "canceled"],
  ])("%s → %s (qualquer forma de pagamento)", (event, action) => {
    for (const method of ["CREDIT_CARD", "PIX", "BOLETO"]) {
      expect(ok(body(event, method))).toMatchObject({ kind: "financial", action });
    }
  });

  // C4b-2 (E7): PAYMENT_RESTORED virou evento financeiro — cobrança removida e restaurada,
  // paga depois, deve conceder (E6 X3c); antes era só conciliação e o pagamento caía em ignored_stale.
  it("PAYMENT_RESTORED → financeiro/restored (qualquer forma de pagamento)", () => {
    for (const method of ["CREDIT_CARD", "PIX", "BOLETO"]) {
      expect(ok(body("PAYMENT_RESTORED", method))).toMatchObject({ kind: "financial", action: "restored" });
    }
  });

  it.each([
    ["PAYMENT_PARTIALLY_REFUNDED", "partial_refund"],
    ["PAYMENT_REFUND_IN_PROGRESS", "refund_in_progress"],
    ["PAYMENT_RECEIVED_IN_CASH_UNDONE", "received_in_cash_undone"],
  ])("%s → conciliação (%s), sem ação financeira", (event, reason) => {
    const e = ok(body(event, "CREDIT_CARD"));
    expect(e).toMatchObject({ kind: "reconcile", reason });
    expect(e).not.toHaveProperty("action");
  });

  it.each([
    ["PAYMENT_CHARGEBACK_REQUESTED", "requested"],
    ["PAYMENT_CHARGEBACK_DISPUTE", "in_dispute"],
    ["PAYMENT_AWAITING_CHARGEBACK_REVERSAL", "awaiting_reversal"],
  ])("%s → disputa (%s), sem efeito financeiro", (event, stage) => {
    const e = ok(body(event, "CREDIT_CARD"));
    expect(e).toMatchObject({ kind: "dispute", stage });
    expect(e).not.toHaveProperty("action");
  });
});

describe("normalizeAsaasEvent: irrelevantes, desconhecidos e inválidos", () => {
  it("eventos conhecidos sem efeito são classificados como irrelevantes (sem exigir payment)", () => {
    for (const event of IRRELEVANT_ASAAS_EVENTS) {
      expect(ok({ id: `evt_${event}`, event })).toMatchObject({ kind: "ignored", reason: "irrelevant" });
    }
  });

  it("evento desconhecido é classificado explicitamente, sem concessão", () => {
    expect(ok({ id: "evt_x", event: "PAYMENT_SOMETHING_NEW", payment: { id: "pay_1" } })).toMatchObject({ kind: "ignored", reason: "unknown" });
    expect(ok({ id: "evt_y", event: "constructor" })).toMatchObject({ kind: "ignored", reason: "unknown" });
  });

  it("corpo inválido: sem id do evento, sem tipo ou não-objeto", () => {
    expect(normalizeAsaasEvent({ event: "PAYMENT_RECEIVED" })).toEqual({ ok: false, issues: ["id"] });
    expect(normalizeAsaasEvent({ id: "evt_1" })).toEqual({ ok: false, issues: ["event"] });
    expect(normalizeAsaasEvent("texto")).toMatchObject({ ok: false });
    expect(normalizeAsaasEvent(null)).toMatchObject({ ok: false });
  });

  it("evento relevante sem payment ou com campos financeiros ausentes/inválidos é recusado", () => {
    expect(normalizeAsaasEvent({ id: "evt_1", event: "PAYMENT_RECEIVED" })).toEqual({ ok: false, issues: ["payment"] });
    const missing = body("PAYMENT_RECEIVED");
    const { value: _value, dueDate: _due, ...noMoney } = missing.payment;
    expect(normalizeAsaasEvent({ ...missing, payment: noMoney })).toEqual({ ok: false, issues: ["payment.value", "payment.dueDate"] });
    expect(normalizeAsaasEvent(body("PAYMENT_RECEIVED", "PIX", { value: -1 }))).toMatchObject({ ok: false, issues: ["payment.value"] });
    expect(normalizeAsaasEvent(body("PAYMENT_RECEIVED", "PIX", { dueDate: "31/01/2027" }))).toMatchObject({ ok: false, issues: ["payment.dueDate"] });
    expect(normalizeAsaasEvent(body("PAYMENT_OVERDUE", "PIX", { customer: "" }))).toMatchObject({ ok: false, issues: ["payment.customer"] });
    expect(normalizeAsaasEvent(body("PAYMENT_REFUNDED", "PIX", { billingType: undefined }))).toMatchObject({ ok: false, issues: ["payment.billingType"] });
  });

  it("mensagens de erro não repetem valores recebidos", () => {
    const result = normalizeAsaasEvent(body("PAYMENT_RECEIVED", "PIX", { dueDate: "12345678909" }));
    expect(JSON.stringify(result)).not.toContain("12345678909");
  });
});

describe("normalizeAsaasEvent: objeto normalizado", () => {
  it("contém só ids, valor em centavos, datas e forma de pagamento", () => {
    const e = ok(body("PAYMENT_RECEIVED", "PIX"));
    expect(e).toEqual({
      eventId: "evt_PAYMENT_RECEIVED_PIX",
      eventType: "PAYMENT_RECEIVED",
      occurredAt: "2027-01-31 10:15:00",
      kind: "financial",
      action: "confirmed",
      charge: {
        paymentId: "pay_123",
        customerId: "cus_9",
        subscriptionId: "sub_7",
        method: "pix",
        amountCents: 2990,
        dueDate: "2027-01-31",
        originalDueDate: "2027-01-31",
        externalReference: "biz-1",
      },
    });
  });

  it("nenhum dado pessoal, de cartão ou de Pix sai no objeto normalizado", () => {
    for (const event of ["PAYMENT_RECEIVED", "PAYMENT_CONFIRMED", "PAYMENT_PARTIALLY_REFUNDED", "PAYMENT_CHARGEBACK_REQUESTED"]) {
      for (const method of ["CREDIT_CARD", "PIX", "BOLETO"]) {
        const dump = JSON.stringify(ok(body(event, method)));
        for (const secret of ["Ana Souza", "ana@salao.test", "12345678909", "tok_SECRETO", "4444", "E123", "Salão da Ana", "28.41", "invoiceUrl", "acc_1"]) {
          expect(dump, `${event}/${method}`).not.toContain(secret);
        }
      }
    }
  });

  it("cobrança avulsa (pacote) sem assinatura e sem vencimento original", () => {
    const e = ok(body("PAYMENT_RECEIVED", "PIX", { subscription: null, originalDueDate: undefined, value: 8, externalReference: "pack:biz-1:x" }));
    expect(e).toMatchObject({ charge: { subscriptionId: null, originalDueDate: null, amountCents: 800, externalReference: "pack:biz-1:x" } });
  });
});

describe("normalizeAsaasEvent: propriedades herdadas do JavaScript", () => {
  const inherited = ["constructor", "toString", "__proto__", "hasOwnProperty", "valueOf"];

  it.each(inherited)("billingType %s não vira função/objeto: forma 'other' e conciliação, sem concessão", (billingType) => {
    for (const event of ["PAYMENT_CONFIRMED", "PAYMENT_RECEIVED"]) {
      const e = ok(body(event, billingType));
      expect(e).toMatchObject({ kind: "reconcile", reason: "unsupported_method" });
      if (!("charge" in e)) throw new Error("sem charge");
      expect(typeof e.charge.method).toBe("string");
      expect(e.charge.method).toBe("other");
    }
    // eventos sem dependência da forma de pagamento continuam com method string
    const overdue = ok(body("PAYMENT_OVERDUE", billingType));
    if (!("charge" in overdue)) throw new Error("sem charge");
    expect(overdue.charge.method).toBe("other");
  });

  it.each(inherited)("evento %s é desconhecido", (event) => {
    expect(ok({ id: "evt", event, payment: { id: "pay" } })).toMatchObject({ kind: "ignored", reason: "unknown" });
  });

  it("nenhum campo normalizado é função ou objeto inesperado", () => {
    const walk = (value: unknown, path: string) => {
      if (typeof value === "function") throw new Error(`função em ${path}`);
      if (value && typeof value === "object") {
        if (path !== "event" && path !== "event.charge") throw new Error(`objeto inesperado em ${path}`);
        for (const [k, v] of Object.entries(value)) walk(v, `${path}.${k}`);
      }
    };
    for (const billingType of inherited) {
      for (const event of ["PAYMENT_CONFIRMED", "PAYMENT_RECEIVED", "PAYMENT_REFUNDED", "PAYMENT_CHARGEBACK_DISPUTE"]) {
        walk(ok(body(event, billingType)), "event");
      }
    }
  });
});


describe("normalizeAsaasEvent: eventos de assinatura (C4b-3/E8)", () => {
  // Corpo no formato do webhook do Asaas para eventos de assinatura.
  function subBody(event: string, subscription: Record<string, unknown> = {}) {
    return {
      id: `evt_${event}`,
      event,
      dateCreated: "2027-01-31 10:15:00",
      subscription: {
        id: "sub_7",
        customer: "cus_9",
        status: "ACTIVE",
        value: 29.9,
        nextDueDate: "2027-02-28",
        cycle: "MONTHLY",
        billingType: "CREDIT_CARD",
        deleted: false,
        externalReference: "biz-1",
        ...subscription,
      },
    };
  }

  it.each([
    ["SUBSCRIPTION_CREATED", "created"],
    ["SUBSCRIPTION_UPDATED", "updated"],
    ["SUBSCRIPTION_INACTIVATED", "inactivated"],
    ["SUBSCRIPTION_DELETED", "deleted"],
  ])("%s → subscription/%s, com os fatos da assinatura", (event, action) => {
    expect(ok(subBody(event))).toMatchObject({
      kind: "subscription",
      action,
      subscription: {
        subscriptionId: "sub_7",
        customerId: "cus_9",
        status: "ACTIVE",
        amountCents: 2990,
        nextDueDate: "2027-02-28",
        deleted: false,
      },
    });
  });

  it("SUBSCRIPTION_CANCELED não existe no provedor → ignored/unknown (premissa corrigida)", () => {
    expect(ok(subBody("SUBSCRIPTION_CANCELED"))).toMatchObject({ kind: "ignored", reason: "unknown" });
  });

  it("eventos de Split de assinatura → ignored/irrelevant (sem split)", () => {
    for (const event of ["SUBSCRIPTION_SPLIT_CREATED", "SUBSCRIPTION_SPLIT_UPDATED", "SUBSCRIPTION_SPLIT_REMOVED"]) {
      expect(ok(subBody(event))).toMatchObject({ kind: "ignored", reason: "irrelevant" });
    }
  });

  it("outro SUBSCRIPTION_* desconhecido → ignored/unknown", () => {
    expect(ok(subBody("SUBSCRIPTION_FROZEN"))).toMatchObject({ kind: "ignored", reason: "unknown" });
  });

  it("evento de assinatura sem o objeto subscription → inválido", () => {
    const r = normalizeAsaasEvent({ id: "evt", event: "SUBSCRIPTION_UPDATED", dateCreated: "2027-01-31 10:15:00" });
    expect(r.ok).toBe(false);
  });

  it("evento de assinatura sem value/nextDueDate → inválido", () => {
    const r = normalizeAsaasEvent(subBody("SUBSCRIPTION_UPDATED", { value: undefined, nextDueDate: undefined }));
    expect(r.ok).toBe(false);
  });

  it("SUBSCRIPTION_DELETED traz deleted=true", () => {
    expect(ok(subBody("SUBSCRIPTION_DELETED", { deleted: true, status: "ACTIVE" }))).toMatchObject({
      kind: "subscription",
      action: "deleted",
      subscription: { deleted: true },
    });
  });

  it("nenhum dado pessoal do corpo vai para o evento normalizado", () => {
    const e = ok({
      ...subBody("SUBSCRIPTION_UPDATED"),
      subscription: {
        ...(subBody("SUBSCRIPTION_UPDATED").subscription as Record<string, unknown>),
        customerName: "Ana Souza",
        email: "ana@salao.test",
      },
    });
    expect(JSON.stringify(e)).not.toContain("Ana Souza");
    expect(JSON.stringify(e)).not.toContain("ana@salao.test");
  });
});
