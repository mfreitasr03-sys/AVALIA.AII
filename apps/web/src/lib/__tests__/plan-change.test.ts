import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const { syncPlanChange, requestPlanChange } = await import("@/lib/billing/plan-change");
const { BillingError } = await import("@/lib/billing/types");

const CLAIM = { status: "claimed", sync_token: "tok", provider_subscription_id: "sub_1", target_cents: 2990, kind: "apply" };

function fakeAdmin(over: Record<string, unknown> = {}) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const admin = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      if (name in over) return over[name];
      if (name === "claim_plan_change_sync") return { data: [CLAIM], error: null };
      if (name === "finish_plan_change_sync") return { data: "recorded", error: null };
      throw new Error(`rpc inesperada ${name}`);
    },
    from: () => ({
      select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { provider_subscription_id: "sub_1" }, error: null }) }) }),
    }),
  };
  return { admin: admin as never, calls };
}
const sub = (amountCents: number, method = "pix") => ({ id: "sub_1", customerId: "cus_1", status: "active", amountCents, cycle: "monthly", method, nextDueDate: "2027-01-10", endDate: null, externalReference: null, deleted: false });
const charge = (amountCents: number, status = "pending") => ({ id: "pay", customerId: "cus_1", subscriptionId: "sub_1", status, amountCents, dueDate: "2027-01-10", paymentDate: null, method: "pix", checkoutUrl: null, externalReference: null, deleted: false });
function provider(over: Record<string, unknown> = {}) {
  return {
    updateSubscription: vi.fn(async () => sub(2990)),
    getSubscription: vi.fn(async () => sub(2990)),
    listSubscriptionCharges: vi.fn(async () => [charge(5990, "received"), charge(2990)]),
    ...over,
  };
}
const finishOutcome = (calls: { name: string; args: Record<string, unknown> }[]) => calls.find((c) => c.name === "finish_plan_change_sync")?.args.p_outcome;

describe("syncPlanChange (C4b-1)", () => {
  it("confirmado pela leitura (cobrança paga com outro valor é ignorada) → done", async () => {
    const { admin, calls } = fakeAdmin();
    const p = provider();
    expect(await syncPlanChange(admin, () => p as never, "chg")).toEqual({ sync: "done" });
    expect(p.updateSubscription).toHaveBeenCalledWith("sub_1", { amountCents: 2990, updatePendingCharges: true });
    expect(finishOutcome(calls)).toBe("done");
    expect(calls.find((c) => c.name === "finish_plan_change_sync")?.args.p_token).toBe("tok");
  });

  it("PUT ok mas cobrança pendente com valor antigo → mismatch (pendente, não sucesso)", async () => {
    const { admin, calls } = fakeAdmin();
    const p = provider({ listSubscriptionCharges: vi.fn(async () => [charge(5990)]) });
    expect(await syncPlanChange(admin, () => p as never, "chg")).toMatchObject({ sync: "pending" });
    expect(finishOutcome(calls)).toBe("mismatch");
  });

  it("timeout no PUT e leitura ainda com valor antigo → uncertain (pendente)", async () => {
    const { admin, calls } = fakeAdmin();
    const p = provider({
      updateSubscription: vi.fn(async () => { throw new BillingError("x", "uncertain"); }),
      getSubscription: vi.fn(async () => sub(5990)),
    });
    expect(await syncPlanChange(admin, () => p as never, "chg")).toMatchObject({ sync: "pending" });
    expect(finishOutcome(calls)).toBe("uncertain");
  });

  it("leitura indisponível → unavailable (pendente); recusa 400 com erros do Asaas → failed", async () => {
    const down = fakeAdmin();
    const p1 = provider({ getSubscription: vi.fn(async () => { throw new BillingError("x", "unavailable", 503); }) });
    expect(await syncPlanChange(down.admin, () => p1 as never, "chg")).toMatchObject({ sync: "pending" });
    expect(finishOutcome(down.calls)).toBe("unavailable");
    const refused = fakeAdmin();
    const p2 = provider({ updateSubscription: vi.fn(async () => { throw new BillingError("x", "rejected", 400, ["invalid_value"]); }) });
    expect(await syncPlanChange(refused.admin, () => p2 as never, "chg")).toMatchObject({ sync: "failed" });
    expect(finishOutcome(refused.calls)).toBe("refused");
    expect(p2.getSubscription).not.toHaveBeenCalled();
  });

  it("reserva em uso, quarentena ou nada a fazer: nenhuma chamada ao provedor", async () => {
    for (const status of ["in_progress", "quarantine", "nothing"]) {
      const { admin } = fakeAdmin({ claim_plan_change_sync: { data: [{ ...CLAIM, status }], error: null } });
      const p = provider();
      expect(await syncPlanChange(admin, () => p as never, "chg")).toEqual({ sync: status });
      expect(p.updateSubscription).not.toHaveBeenCalled();
    }
  });

  it("resultado não registrado (reserva perdida) → pendente, nunca done", async () => {
    const { admin } = fakeAdmin({ finish_plan_change_sync: { data: "lost", error: null } });
    expect(await syncPlanChange(admin, () => provider() as never, "chg")).toMatchObject({ sync: "pending" });
  });
});

describe("requestPlanChange (C4b-1)", () => {
  it("cartão recusado antes de qualquer gravação; leitura indisponível → retry", async () => {
    const { admin, calls } = fakeAdmin();
    const card = provider({ getSubscription: vi.fn(async () => sub(2990, "card")) });
    expect(await requestPlanChange(admin, () => card as never, { businessId: "biz", plan: "profissional", confirmUpgrade: true })).toEqual({
      status: "refused",
      reason: "card_not_supported",
    });
    expect(calls).toHaveLength(0);
    const down = provider({ getSubscription: vi.fn(async () => { throw new BillingError("x", "unavailable", 503); }) });
    expect(await requestPlanChange(admin, () => down as never, { businessId: "biz", plan: "profissional", confirmUpgrade: true })).toMatchObject({
      status: "retry",
    });
  });
});
