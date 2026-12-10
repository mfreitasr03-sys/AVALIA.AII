import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const { abandonPendingCheckout } = await import("@/lib/billing/abandon-checkout");

function fakeAdmin(over: Record<string, unknown> = {}) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const admin = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      if (name in over) return over[name];
      throw new Error(`rpc inesperada ${name}`);
    },
  };
  return { admin: admin as never, calls };
}

describe("abandonPendingCheckout (E9; descarte do checkout em voo, M1 da E5.1)", () => {
  it("ok → abandoned", async () => {
    const { admin } = fakeAdmin({ abandon_pending_checkout: { data: "ok", error: null } });
    expect(await abandonPendingCheckout(admin, { businessId: "biz" })).toEqual({ status: "abandoned" });
  });

  it("recusas do banco viram refused com o motivo", async () => {
    for (const reason of ["not_open", "in_progress", "too_recent", "unknown_business"]) {
      const f = fakeAdmin({ abandon_pending_checkout: { data: reason, error: null } });
      expect(await abandonPendingCheckout(f.admin, { businessId: "biz" })).toEqual({ status: "refused", reason });
    }
  });

  it("erro de rpc ou retorno sem texto vira retry", async () => {
    const { admin, calls } = fakeAdmin({ abandon_pending_checkout: { data: null, error: { code: "XX000" } } });
    expect(await abandonPendingCheckout(admin, { businessId: "biz" })).toMatchObject({ status: "retry" });
    expect(calls[0]).toEqual({ name: "abandon_pending_checkout", args: { p_business_id: "biz" } });
    const weird = fakeAdmin({ abandon_pending_checkout: { data: 42, error: null } });
    expect(await abandonPendingCheckout(weird.admin, { businessId: "biz" })).toMatchObject({ status: "retry" });
  });
});
