import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const { startSubscription, payerSchema } = await import("@/lib/billing/subscribe");
const { BillingError } = await import("@/lib/billing/types");

type Rpc = (name: string, args: Record<string, unknown>) => { data: unknown; error: { code: string } | null };

const BEGIN_OK = { status: "ok", row_id: "row-1", provider_customer_id: null, provider_subscription_id: null, first_due_date: "2026-12-12", checkout_token: "tok-1" };
function fakeAdmin(rpc: Partial<Record<string, Rpc>> = {}) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const admin = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      const handler = rpc[name];
      if (handler) return handler(name, args);
      if (name === "begin_subscription_checkout") return { data: [BEGIN_OK], error: null };
      if (name === "link_billing_subscription") return { data: "linked", error: null };
      if (name === "release_subscription_checkout") return { data: true, error: null };
      if (name === "mark_checkout_creation") return { data: "marked", error: null };
      if (name === "clear_checkout_creation") return { data: "cleared", error: null };
      throw new Error(`rpc inesperada ${name}`);
    },
  };
  return { admin: admin as never, calls };
}

const sub = (over: Record<string, unknown> = {}) => ({
  id: "sub_1", customerId: "cus_1", status: "active", amountCents: 2990, cycle: "monthly", method: "pix",
  nextDueDate: "2026-12-12", endDate: null, externalReference: "row-1", deleted: false, ...over,
});
function fakeProvider(over: Record<string, unknown> = {}) {
  return {
    name: "fake",
    findCustomerByExternalReference: vi.fn(async () => null),
    createCustomer: vi.fn(async () => ({ id: "cus_1", externalReference: "biz", deleted: false })),
    findSubscriptionByExternalReference: vi.fn(async () => null),
    createSubscription: vi.fn(async () => sub()),
    listSubscriptionCharges: vi.fn(async () => [{ id: "pay_1", deleted: false, checkoutUrl: "https://asaas.test/i/pay_1" }]),
    ...over,
  };
}
const input = { businessId: "biz", plan: "essencial" as const, method: "pix" as const, payer: { name: "Ana Souza", document: "123.456.789-09" } };
const run = (provider: ReturnType<typeof fakeProvider>, admin = fakeAdmin().admin) => startSubscription(admin, () => provider as never, input);

describe("startSubscription (C4a)", () => {
  it("pagador: documento normalizado (só dígitos, 11 ou 14); inválido recusado sem tocar no banco", async () => {
    expect(payerSchema.parse({ name: "Ana", document: "12.345.678/0001-90" }).document).toBe("12345678000190");
    const { admin, calls } = fakeAdmin();
    expect(await startSubscription(admin, () => fakeProvider() as never, { ...input, payer: { name: "Ana", document: "1234" } })).toEqual({
      status: "refused",
      reason: "invalid_payer",
    });
    expect(calls).toHaveLength(0);
  });

  it("caminho feliz: valor do catálogo, referência = linha, vencimento do banco; cliente vinculado antes da assinatura", async () => {
    const provider = fakeProvider();
    const { admin, calls } = fakeAdmin();
    expect(await run(provider, admin)).toEqual({ status: "checkout", subscriptionRowId: "row-1", checkoutUrl: "https://asaas.test/i/pay_1", dueDate: "2026-12-12" });
    expect(provider.createCustomer).toHaveBeenCalledWith(expect.objectContaining({ document: "12345678909", externalReference: "biz" }));
    expect(provider.createSubscription).toHaveBeenCalledWith(
      expect.objectContaining({ customerId: "cus_1", amountCents: 2990, method: "pix", nextDueDate: "2026-12-12", externalReference: "row-1" }),
    );
    expect(calls.map((c) => [c.name, c.args.p_step ?? c.args.p_subscription_id ?? null])).toEqual([
      ["begin_subscription_checkout", null],
      ["mark_checkout_creation", "customer"], // marcador gravado ANTES de criar
      ["link_billing_subscription", null],
      ["mark_checkout_creation", "subscription"],
      ["link_billing_subscription", "sub_1"],
      ["release_subscription_checkout", null],
    ]);
    expect(calls.filter((c) => c.name !== "begin_subscription_checkout").every((c) => c.args.p_token === "tok-1")).toBe(true);
  });

  it("recusa do banco é repassada (already_subscribed, provider_conflict...)", async () => {
    const { admin } = fakeAdmin({ begin_subscription_checkout: () => ({ data: [{ ...BEGIN_OK, status: "provider_conflict" }], error: null }) });
    const provider = fakeProvider();
    expect(await run(provider, admin)).toEqual({ status: "refused", reason: "provider_conflict" });
    expect(provider.createCustomer).not.toHaveBeenCalled();
  });

  it("assinatura encontrada pela referência com outro cliente ou outro valor → conflict, nada vinculado", async () => {
    for (const other of [{ customerId: "cus_X" }, { amountCents: 5990 }]) {
      const { admin, calls } = fakeAdmin();
      const provider = fakeProvider({ findSubscriptionByExternalReference: vi.fn(async () => sub(other)) });
      expect(await run(provider, admin)).toMatchObject({ status: "conflict", step: "subscription" });
      expect(provider.createSubscription).not.toHaveBeenCalled();
      expect(calls.filter((c) => c.args.p_subscription_id)).toHaveLength(0);
    }
  });

  it("recusa do Asaas (rejected/auth) → conflict; indisponível → retry; mais de um cliente com a referência → conflict", async () => {
    const rejected = fakeProvider({ createCustomer: vi.fn(async () => { throw new BillingError("x", "rejected", 400, ["invalid_cpfCnpj"]); }) });
    expect(await run(rejected)).toMatchObject({ status: "conflict", step: "customer", reason: "rejected (HTTP 400)" });
    const down = fakeProvider({ findCustomerByExternalReference: vi.fn(async () => { throw new BillingError("x", "unavailable", 503); }) });
    expect(await run(down)).toMatchObject({ status: "retry", step: "customer" });
    const dup = fakeProvider({ findCustomerByExternalReference: vi.fn(async () => { throw new BillingError("x", "conflict"); }) });
    expect(await run(dup)).toMatchObject({ status: "conflict", step: "customer" });
  });

  it("criação incerta nunca é repetida na mesma chamada: unconfirmed, marcador mantido", async () => {
    const provider = fakeProvider({ createSubscription: vi.fn(async () => { throw new BillingError("x", "uncertain"); }) });
    const { admin, calls } = fakeAdmin();
    expect(await run(provider, admin)).toMatchObject({ status: "unconfirmed", step: "subscription" });
    expect(calls.some((c) => c.name === "clear_checkout_creation")).toBe(false);
    expect(provider.createSubscription).toHaveBeenCalledTimes(1);
    expect(provider.findSubscriptionByExternalReference).toHaveBeenCalledTimes(2); // antes e depois da tentativa
  });

  it("vínculo recusado (conflict) → conflict; erro do banco → retry", async () => {
    const conflict = fakeAdmin({ link_billing_subscription: () => ({ data: "conflict", error: null }) });
    expect(await run(fakeProvider(), conflict.admin)).toMatchObject({ status: "conflict", step: "link_customer" });
    const down = fakeAdmin({ link_billing_subscription: () => ({ data: null, error: { code: "08006" } }) });
    expect(await run(fakeProvider(), down.admin)).toMatchObject({ status: "retry", step: "link_customer" });
  });

  it("provedor sem configuração → conflict sem requisições", async () => {
    const { admin } = fakeAdmin();
    const err = Object.assign(new Error("ASAAS_API_KEY"), { name: "MissingConfigError" });
    const res = await startSubscription(admin, () => { throw err; }, input);
    expect(res).toMatchObject({ status: "conflict", reason: "ASAAS_API_KEY" });
  });

  it("outra execução em andamento (in_progress): nenhuma chamada ao provedor nem vínculo", async () => {
    const { admin, calls } = fakeAdmin({
      begin_subscription_checkout: () => ({ data: [{ ...BEGIN_OK, status: "in_progress", checkout_token: null }], error: null }),
    });
    const provider = fakeProvider();
    expect(await run(provider, admin)).toEqual({ status: "in_progress" });
    expect(provider.findCustomerByExternalReference).not.toHaveBeenCalled();
    expect(provider.createCustomer).not.toHaveBeenCalled();
    expect(calls.map((c) => c.name)).toEqual(["begin_subscription_checkout"]);
  });

  it("reserva assumida por outra execução (lost): retry sem seguir para a assinatura; reserva liberada só pelo token", async () => {
    const { admin, calls } = fakeAdmin({ link_billing_subscription: () => ({ data: "lost", error: null }) });
    const provider = fakeProvider();
    expect(await run(provider, admin)).toMatchObject({ status: "retry", step: "link_customer" });
    expect(provider.createSubscription).not.toHaveBeenCalled();
    expect(calls.at(-1)).toMatchObject({ name: "release_subscription_checkout", args: { p_row_id: "row-1", p_token: "tok-1" } });
  });

  it("reserva liberada mesmo em falha; erro ao liberar não muda o resultado", async () => {
    const { admin, calls } = fakeAdmin({ release_subscription_checkout: () => ({ data: null, error: { code: "08006" } }) });
    const provider = fakeProvider({ createSubscription: vi.fn(async () => { throw new BillingError("x", "uncertain"); }) });
    expect(await run(provider, admin)).toMatchObject({ status: "unconfirmed", step: "subscription" });
    expect(calls.at(-1)!.name).toBe("release_subscription_checkout");
  });

  it("criação anterior não confirmada (already_marked) e busca vazia: NÃO cria", async () => {
    const { admin } = fakeAdmin({ mark_checkout_creation: () => ({ data: "already_marked", error: null }) });
    const provider = fakeProvider();
    expect(await run(provider, admin)).toMatchObject({ status: "unconfirmed", step: "customer" });
    expect(provider.createCustomer).not.toHaveBeenCalled();
  });

  it("criação anterior não confirmada mas encontrada pela busca: usa (sem marcar nem criar)", async () => {
    const { admin, calls } = fakeAdmin({ mark_checkout_creation: () => ({ data: "already_marked", error: null }) });
    const provider = fakeProvider({
      findCustomerByExternalReference: vi.fn(async () => ({ id: "cus_1", externalReference: "biz", deleted: false })),
      findSubscriptionByExternalReference: vi.fn(async () => sub()),
    });
    expect((await run(provider, admin)).status).toBe("checkout");
    expect(calls.some((c) => c.name === "mark_checkout_creation")).toBe(false);
    expect(provider.createCustomer).not.toHaveBeenCalled();
    expect(provider.createSubscription).not.toHaveBeenCalled();
  });

  it("classificação: só 400 com erros do Asaas e 401/403 limpam o marcador; o resto mantém (unconfirmed)", async () => {
    const keeps = [
      new BillingError("x", "rejected", 400), // 400 sem erros do Asaas
      new BillingError("x", "rate_limited", 429, ["too_many"]),
      new BillingError("x", "not_found", 404),
      new BillingError("x", "rejected", 409, ["conflict"]),
      new BillingError("x", "rejected", 422, ["invalid"]),
      new BillingError("x", "rejected", 408),
      new BillingError("x", "auth", 407),
      new BillingError("x", "config"),
    ];
    for (const err of keeps) {
      const { admin, calls } = fakeAdmin();
      expect(await run(fakeProvider({ createSubscription: vi.fn(async () => { throw err; }) }), admin), `${err.kind} ${err.httpStatus}`).toMatchObject({
        status: "unconfirmed",
      });
      expect(calls.some((c) => c.name === "clear_checkout_creation")).toBe(false);
    }
    for (const err of [new BillingError("x", "auth", 401), new BillingError("x", "auth", 403)]) {
      const { admin, calls } = fakeAdmin();
      expect(await run(fakeProvider({ createSubscription: vi.fn(async () => { throw err; }) }), admin)).toMatchObject({ status: "conflict" });
      expect(calls.some((c) => c.name === "clear_checkout_creation")).toBe(true);
    }
    const refused = fakeAdmin();
    await run(fakeProvider({ createSubscription: vi.fn(async () => { throw new BillingError("x", "rejected", 400, ["invalid_value"]); }) }), refused.admin);
    expect(refused.calls.find((c) => c.name === "clear_checkout_creation")?.args).toMatchObject({ p_step: "subscription", p_token: "tok-1" });
    const weird = fakeAdmin();
    expect(await run(fakeProvider({ createSubscription: vi.fn(async () => { throw new TypeError("boom"); }) }), weird.admin)).toMatchObject({
      status: "unconfirmed",
    });
    expect(weird.calls.some((c) => c.name === "clear_checkout_creation")).toBe(false);
  });

  it("falha ao gravar o marcador: não chama a criação (retry)", async () => {
    const { admin } = fakeAdmin({ mark_checkout_creation: () => ({ data: null, error: { code: "08006" } }) });
    const provider = fakeProvider();
    expect(await run(provider, admin)).toMatchObject({ status: "retry", step: "customer" });
    expect(provider.createCustomer).not.toHaveBeenCalled();
  });
});
