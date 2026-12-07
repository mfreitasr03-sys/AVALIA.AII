import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const { purchasePack, reconcilePackPurchase, packReference } = await import("@/lib/billing/pack-purchase");
const { BillingError } = await import("@/lib/billing/types");

type Rpc = (name: string, args: Record<string, unknown>) => { data: unknown; error: { code: string } | null };

const BEGIN_OK = {
  status: "ok",
  purchase_id: "pur-1",
  provider_customer_id: "cus_1",
  provider_charge_id: null,
  amount_cents: 800,
  credits: 5,
  due_date: "2026-12-07",
  purchase_token: "tok-1",
};
const CLAIM_OK = {
  status: "ok",
  purchase_token: "tok-9",
  business_id: "biz",
  plan: "essencial",
  amount_cents: 800,
  credits: 5,
  provider_customer_id: "cus_1",
  provider_charge_id: null,
  charge_create_started_at: "2026-12-07T10:00:00.000Z",
};
const REF = "pack:biz:pur-1";

function fakeAdmin(rpc: Partial<Record<string, Rpc>> = {}, events: string[] = []) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const admin = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      events.push(`rpc:${name}`);
      const handler = rpc[name];
      if (handler) return handler(name, args);
      if (name === "begin_pack_purchase") return { data: [BEGIN_OK], error: null };
      if (name === "claim_pack_purchase") return { data: [CLAIM_OK], error: null };
      if (name === "mark_pack_charge_creation") return { data: "marked", error: null };
      if (name === "link_pack_charge") return { data: "linked", error: null };
      if (name === "fail_pack_purchase") return { data: "failed", error: null };
      if (name === "release_pack_purchase") return { data: true, error: null };
      throw new Error(`rpc inesperada ${name}`);
    },
  };
  return { admin: admin as never, calls };
}

const charge = (over: Record<string, unknown> = {}) => ({
  id: "pay_1",
  customerId: "cus_1",
  subscriptionId: null,
  status: "pending",
  amountCents: 800,
  dueDate: "2026-12-07",
  method: "pix",
  checkoutUrl: "https://asaas.test/i/pay_1",
  externalReference: REF,
  deleted: false,
  ...over,
});
function fakeProvider(over: Record<string, (...args: never[]) => Promise<unknown>> = {}, events: string[] = []) {
  const impls: Record<string, (...args: never[]) => Promise<unknown>> = {
    findChargeByExternalReference: async () => null,
    createCharge: async () => charge(),
    getCharge: async () => charge(),
    ...over,
  };
  const provider: Record<string, unknown> = { name: "fake" };
  for (const [name, fn] of Object.entries(impls)) {
    provider[name] = vi.fn(async (...args: never[]) => {
      events.push(`provider:${name}`);
      return fn(...args);
    });
  }
  return provider as {
    name: string;
    findChargeByExternalReference: ReturnType<typeof vi.fn>;
    createCharge: ReturnType<typeof vi.fn>;
    getCharge: ReturnType<typeof vi.fn>;
  };
}
const input = { businessId: "biz", plan: "essencial" as const, method: "pix" as const };
const run = (provider: ReturnType<typeof fakeProvider>, admin = fakeAdmin().admin) => purchasePack(admin, () => provider as never, input);

describe("purchasePack (C4e)", () => {
  it("referência do pacote: pack:<business_id>:<purchase_id>", () => {
    expect(packReference("biz", "pur-1")).toBe(REF);
  });

  it("caminho feliz: marcador gravado ANTES de criar; cobrança com referência, valor e vencimento do banco; vínculo ao fim", async () => {
    const events: string[] = [];
    const provider = fakeProvider({}, events);
    const { admin, calls } = fakeAdmin({}, events);
    expect(await run(provider, admin)).toEqual({
      status: "charged",
      purchaseId: "pur-1",
      chargeId: "pay_1",
      checkoutUrl: "https://asaas.test/i/pay_1",
      dueDate: "2026-12-07",
    });
    expect(provider.createCharge).toHaveBeenCalledWith(
      expect.objectContaining({ customerId: "cus_1", amountCents: 800, method: "pix", dueDate: "2026-12-07", externalReference: REF }),
    );
    // Ordem: begin → busca → MARCA → cria → vincula → libera a reserva.
    expect(events).toEqual([
      "rpc:begin_pack_purchase",
      "provider:findChargeByExternalReference",
      "rpc:mark_pack_charge_creation",
      "provider:createCharge",
      "rpc:link_pack_charge",
      "rpc:release_pack_purchase",
    ]);
    expect(calls.find((c) => c.name === "link_pack_charge")?.args).toMatchObject({ p_purchase_id: "pur-1", p_token: "tok-1", p_charge_id: "pay_1", p_customer_id: "cus_1" });
  });

  it("recusas do begin são repassadas sem tocar no provedor (no_customer, provider_conflict, unknown_business, plan_mismatch)", async () => {
    for (const status of ["no_customer", "provider_conflict", "unknown_business", "plan_mismatch"] as const) {
      const { admin } = fakeAdmin({ begin_pack_purchase: () => ({ data: [{ ...BEGIN_OK, status, purchase_id: status === "plan_mismatch" ? "pur-1" : null }], error: null }) });
      const provider = fakeProvider();
      expect(await run(provider, admin)).toMatchObject({ status: "refused", reason: status });
      expect(provider.createCharge).not.toHaveBeenCalled();
      expect(provider.findChargeByExternalReference).not.toHaveBeenCalled();
    }
  });

  it("execução concorrente com a reserva vigente → in_progress, sem chamar o provedor", async () => {
    const { admin } = fakeAdmin({ begin_pack_purchase: () => ({ data: [{ ...BEGIN_OK, status: "in_progress" }], error: null }) });
    const provider = fakeProvider();
    expect(await run(provider, admin)).toEqual({ status: "in_progress", purchaseId: "pur-1" });
    expect(provider.findChargeByExternalReference).not.toHaveBeenCalled();
  });

  it("cobrança já existente na busca (retomada após o vínculo falhar) → vincula sem marcar nem criar", async () => {
    const events: string[] = [];
    const provider = fakeProvider({ findChargeByExternalReference: vi.fn(async () => charge()) }, events);
    const { admin, calls } = fakeAdmin({}, events);
    expect(await run(provider, admin)).toMatchObject({ status: "charged", chargeId: "pay_1" });
    expect(provider.createCharge).not.toHaveBeenCalled();
    expect(calls.some((c) => c.name === "mark_pack_charge_creation")).toBe(false);
    expect(events).toEqual(["rpc:begin_pack_purchase", "provider:findChargeByExternalReference", "rpc:link_pack_charge", "rpc:release_pack_purchase"]);
  });

  it("criação incerta (timeout) nunca é repetida: unconfirmed, UMA criação, marcador mantido, sem fail", async () => {
    const provider = fakeProvider({
      createCharge: vi.fn(async () => {
        throw new BillingError("x", "uncertain");
      }),
    });
    const { admin, calls } = fakeAdmin();
    expect(await run(provider, admin)).toMatchObject({ status: "unconfirmed", purchaseId: "pur-1" });
    expect(provider.createCharge).toHaveBeenCalledTimes(1);
    expect(provider.findChargeByExternalReference).toHaveBeenCalledTimes(2); // antes e depois da tentativa
    expect(calls.some((c) => c.name === "fail_pack_purchase")).toBe(false);
    expect(calls.some((c) => c.name === "link_pack_charge")).toBe(false);
  });

  it("criação incerta mas a cobrança aparece na segunda busca → vinculada (sem segunda criação)", async () => {
    const provider = fakeProvider({
      findChargeByExternalReference: vi.fn().mockResolvedValueOnce(null).mockResolvedValue(charge()),
      createCharge: vi.fn(async () => {
        throw new BillingError("x", "uncertain");
      }),
    });
    const { admin } = fakeAdmin();
    expect(await run(provider, admin)).toMatchObject({ status: "charged", chargeId: "pay_1" });
    expect(provider.createCharge).toHaveBeenCalledTimes(1);
  });

  it("marcador de tentativa anterior sem confirmação (already_marked) → unconfirmed, NENHUMA criação", async () => {
    const provider = fakeProvider();
    const { admin } = fakeAdmin({ mark_pack_charge_creation: () => ({ data: "already_marked", error: null }) });
    expect(await run(provider, admin)).toMatchObject({ status: "unconfirmed", purchaseId: "pur-1" });
    expect(provider.createCharge).not.toHaveBeenCalled();
  });

  it("recusa comprovada (400 com erros do Asaas) → compra encerrada como failed e resultado refused; a compra seguinte é outra e conclui", async () => {
    const provider = fakeProvider({
      createCharge: vi.fn(async () => {
        throw new BillingError("x", "rejected", 400, ["invalid_customer"]);
      }),
    });
    const { admin, calls } = fakeAdmin();
    expect(await run(provider, admin)).toEqual({ status: "refused", reason: "provider_refused", purchaseId: "pur-1" });
    expect(calls.find((c) => c.name === "fail_pack_purchase")?.args).toMatchObject({ p_purchase_id: "pur-1", p_token: "tok-1" });
    // Sem resíduo bloqueante: begin de uma compra nova (outra linha/referência) conclui normalmente.
    const second = fakeAdmin({
      begin_pack_purchase: () => ({ data: [{ ...BEGIN_OK, purchase_id: "pur-2", purchase_token: "tok-2" }], error: null }),
    });
    const provider2 = fakeProvider({
      createCharge: vi.fn(async () => charge({ id: "pay_2", externalReference: "pack:biz:pur-2" })),
      findChargeByExternalReference: vi.fn(async () => null),
    });
    expect(await purchasePack(second.admin, () => provider2 as never, input)).toMatchObject({ status: "charged", purchaseId: "pur-2", chargeId: "pay_2" });
  });

  it("recusa NÃO comprovada (422, ou 400 sem erros do Asaas) → tratada como incerta: unconfirmed, sem fail", async () => {
    for (const err of [new BillingError("x", "rejected", 422), new BillingError("x", "rejected", 400, [])]) {
      const provider = fakeProvider({
        createCharge: vi.fn(async () => {
          throw err;
        }),
      });
      const { admin, calls } = fakeAdmin();
      expect(await run(provider, admin)).toMatchObject({ status: "unconfirmed" });
      expect(calls.some((c) => c.name === "fail_pack_purchase")).toBe(false);
    }
  });

  it("cobrança encontrada com outro cliente ou outro valor → conflict, nada vinculado", async () => {
    for (const other of [{ customerId: "cus_X" }, { amountCents: 1000 }]) {
      const provider = fakeProvider({ findChargeByExternalReference: vi.fn(async () => charge(other)) });
      const { admin, calls } = fakeAdmin();
      expect(await run(provider, admin)).toMatchObject({ status: "conflict", step: "charge" });
      expect(provider.createCharge).not.toHaveBeenCalled();
      expect(calls.some((c) => c.name === "link_pack_charge")).toBe(false);
    }
  });

  it("mais de uma cobrança ativa com a referência no provedor → conflict", async () => {
    const provider = fakeProvider({
      findChargeByExternalReference: vi.fn(async () => {
        throw new BillingError("x", "conflict");
      }),
    });
    expect(await run(provider)).toMatchObject({ status: "conflict", step: "charge" });
  });

  it("vínculo recusado por fencing (lost) → retry; erro do banco no begin → retry", async () => {
    const lost = fakeAdmin({ link_pack_charge: () => ({ data: "lost", error: null }) });
    expect(await run(fakeProvider(), lost.admin)).toMatchObject({ status: "retry", step: "link" });
    const down = fakeAdmin({ begin_pack_purchase: () => ({ data: null, error: { code: "08006" } }) });
    expect(await run(fakeProvider(), down.admin)).toMatchObject({ status: "retry", step: "begin" });
  });

  it("provedor sem configuração → conflict sem requisições", async () => {
    const { admin } = fakeAdmin();
    const err = Object.assign(new Error("ASAAS_API_KEY"), { name: "MissingConfigError" });
    expect(
      await purchasePack(admin, () => {
        throw err;
      }, input),
    ).toMatchObject({ status: "conflict", step: "charge" });
  });
});

describe("reconcilePackPurchase (C4e)", () => {
  const reconcile = (provider: ReturnType<typeof fakeProvider>, admin = fakeAdmin().admin) => reconcilePackPurchase(admin, () => provider as never, "pur-1");

  it("cobrança da criação incerta aparece na busca → valida e vincula; nunca cria", async () => {
    const provider = fakeProvider({ findChargeByExternalReference: vi.fn(async () => charge()) });
    const { admin, calls } = fakeAdmin();
    expect(await reconcile(provider, admin)).toEqual({ status: "linked", purchaseId: "pur-1", chargeId: "pay_1", checkoutUrl: "https://asaas.test/i/pay_1" });
    expect(provider.createCharge).not.toHaveBeenCalled();
    expect(calls.find((c) => c.name === "link_pack_charge")?.args).toMatchObject({ p_token: "tok-9", p_charge_id: "pay_1" });
  });

  it("busca continua vazia → unconfirmed (a compra segue pendente para a próxima retomada)", async () => {
    const provider = fakeProvider();
    expect(await reconcile(provider)).toMatchObject({ status: "unconfirmed", purchaseId: "pur-1" });
    expect(provider.createCharge).not.toHaveBeenCalled();
  });

  it("reserva vigente de outra execução → in_progress, sem chamar o provedor", async () => {
    const { admin } = fakeAdmin({ claim_pack_purchase: () => ({ data: [{ ...CLAIM_OK, status: "in_progress", purchase_token: null }], error: null }) });
    const provider = fakeProvider();
    expect(await reconcile(provider, admin)).toEqual({ status: "in_progress", purchaseId: "pur-1" });
    expect(provider.findChargeByExternalReference).not.toHaveBeenCalled();
  });

  it("compra já charged → already_charged; compra failed/inexistente → nothing", async () => {
    const chargedAdmin = fakeAdmin({
      claim_pack_purchase: () => ({ data: [{ ...CLAIM_OK, status: "nothing", purchase_token: null, provider_charge_id: "pay_1" }], error: null }),
    });
    expect(await reconcile(fakeProvider(), chargedAdmin.admin)).toEqual({ status: "already_charged", purchaseId: "pur-1", chargeId: "pay_1" });
    const nothingAdmin = fakeAdmin({
      claim_pack_purchase: () => ({
        data: [{ status: "nothing", purchase_token: null, business_id: null, plan: null, amount_cents: null, credits: null, provider_customer_id: null, provider_charge_id: null, charge_create_started_at: null }],
        error: null,
      }),
    });
    expect(await reconcile(fakeProvider(), nothingAdmin.admin)).toEqual({ status: "nothing", purchaseId: "pur-1" });
  });

  it("cobrança encontrada com valor divergente → conflict, nada vinculado; busca indisponível → retry", async () => {
    const divergent = fakeProvider({ findChargeByExternalReference: vi.fn(async () => charge({ amountCents: 1000 })) });
    const { admin, calls } = fakeAdmin();
    expect(await reconcile(divergent, admin)).toMatchObject({ status: "conflict", purchaseId: "pur-1" });
    expect(calls.some((c) => c.name === "link_pack_charge")).toBe(false);
    const down = fakeProvider({
      findChargeByExternalReference: vi.fn(async () => {
        throw new BillingError("x", "unavailable", 503);
      }),
    });
    expect(await reconcile(down)).toMatchObject({ status: "retry", purchaseId: "pur-1" });
  });
});
