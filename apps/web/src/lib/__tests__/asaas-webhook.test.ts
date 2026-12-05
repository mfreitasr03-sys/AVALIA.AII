import { describe, expect, it } from "vitest";
import { normalizeAsaasEvent, type NormalizedAsaasEvent } from "@/lib/billing/asaas-events";
import {
  businessFromPackReference,
  packForAmount,
  parseEventMetadata,
  planForSubscriptionAmount,
  saoPauloLocalToIso,
  toEventMetadata,
} from "@/lib/billing/asaas-webhook";

function event(type: string, payment: Record<string, unknown> = {}, extra: Record<string, unknown> = {}): NormalizedAsaasEvent {
  const r = normalizeAsaasEvent({
    id: "evt_1",
    event: type,
    dateCreated: "2027-01-31 10:15:00",
    payment: {
      id: "pay_1",
      customer: "cus_1",
      subscription: "sub_1",
      billingType: "PIX",
      value: 29.9,
      dueDate: "2027-01-31",
      customerName: "Ana Souza",
      email: "ana@salao.test",
      cpfCnpj: "12345678909",
      ...payment,
    },
    ...extra,
  });
  if (!r.ok) throw new Error(r.issues.join(","));
  return r.event;
}

describe("toEventMetadata", () => {
  it("financeiro: só metadados, sem dados pessoais; ida e volta pelo schema", () => {
    const meta = toEventMetadata(event("PAYMENT_RECEIVED"));
    expect(meta).toEqual({
      kind: "financial",
      action: "confirmed",
      reason: null,
      payment_id: "pay_1",
      customer_id: "cus_1",
      subscription_id: "sub_1",
      method: "pix",
      amount_cents: 2990,
      due_date: "2027-01-31",
      original_due_date: null,
      external_reference: null,
      occurred_at: "2027-01-31 10:15:00",
    });
    expect(JSON.stringify(meta)).not.toMatch(/Ana|ana@|12345678909/);
    expect(parseEventMetadata(JSON.parse(JSON.stringify(meta)))).toEqual(meta);
  });

  it("conciliação e disputa guardam o motivo; ignorados e 'recorded' não são gravados", () => {
    expect(toEventMetadata(event("PAYMENT_PARTIALLY_REFUNDED"))).toMatchObject({ kind: "reconcile", reason: "partial_refund", action: null });
    expect(toEventMetadata(event("PAYMENT_CHARGEBACK_DISPUTE"))).toMatchObject({ kind: "dispute", reason: "dispute_in_dispute" });
    expect(toEventMetadata(event("PAYMENT_CONFIRMED"))).toBeNull(); // Pix confirmado: aguarda recebimento
    expect(toEventMetadata(event("PAYMENT_CREATED"))).toBeNull();
  });

  it("externalReference só no formato de referência; texto livre e data inválida viram null", () => {
    expect(toEventMetadata(event("PAYMENT_RECEIVED", { externalReference: "pack:abc:1" }))?.external_reference).toBe("pack:abc:1");
    expect(toEventMetadata(event("PAYMENT_RECEIVED", { externalReference: "Ana Souza 123.456.789-09" }))?.external_reference).toBeNull();
    expect(toEventMetadata(event("PAYMENT_RECEIVED", {}, { dateCreated: "ontem" }))?.occurred_at).toBeNull();
  });

  it("metadados inválidos não passam no schema", () => {
    expect(parseEventMetadata({ kind: "financial" })).toBeNull();
    expect(parseEventMetadata(null)).toBeNull();
  });
});

describe("saoPauloLocalToIso", () => {
  it("converte a hora local de São Paulo para UTC, sem depender do fuso do processo", () => {
    expect(saoPauloLocalToIso("2027-01-31 10:15:00")).toBe("2027-01-31T13:15:00.000Z");
    expect(saoPauloLocalToIso("2027-01-31T23:59")).toBe("2027-02-01T02:59:00.000Z");
    expect(saoPauloLocalToIso("2028-02-29 00:00:00")).toBe("2028-02-29T03:00:00.000Z");
  });

  it("formato ou data inválidos → null (nunca um instante inventado)", () => {
    for (const value of [null, "", "2027-02-30 10:00:00", "31/01/2027 10:00", "2027-01-31", "2027-01-31 10:15:00Z"]) {
      expect(saoPauloLocalToIso(value)).toBeNull();
    }
  });
});

describe("catálogo e referências", () => {
  it("plano e pacote pelo valor", () => {
    expect(planForSubscriptionAmount(2990)).toBe("essencial");
    expect(planForSubscriptionAmount(5990)).toBe("profissional");
    expect(planForSubscriptionAmount(25000)).toBeNull();
    expect(packForAmount(800)).toEqual({ plan: "essencial", credits: 5 });
    expect(packForAmount(1000)).toEqual({ plan: "profissional", credits: 10 });
    expect(packForAmount(2990)).toBeNull();
  });

  it("referência de pacote: pack:<uuid do negócio>:<id da compra>", () => {
    const biz = "8d7f6c1e-2b3a-4c5d-9e0f-1a2b3c4d5e6f";
    expect(businessFromPackReference(`pack:${biz}:compra_1`)).toBe(biz);
    for (const ref of [null, "pack:nao-uuid:1", `pack:${biz}`, `${biz}`, `pack:${biz}:x y`]) {
      expect(businessFromPackReference(ref)).toBeNull();
    }
  });
});
