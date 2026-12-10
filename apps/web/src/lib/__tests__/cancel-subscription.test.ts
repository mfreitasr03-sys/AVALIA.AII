import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const { requestCancellation, revertCancellation } = await import("@/lib/billing/cancel-subscription");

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

describe("requestCancellation (C4b-2)", () => {
  it("ok → requested com o cancel_at; duplicate devolve o mesmo cancel_at", async () => {
    const { admin } = fakeAdmin({
      request_subscription_cancellation: { data: [{ status: "ok", cancel_at: "2027-01-10" }], error: null },
    });
    expect(await requestCancellation(admin, { businessId: "biz" })).toEqual({ status: "requested", cancelAt: "2027-01-10" });
    const dup = fakeAdmin({
      request_subscription_cancellation: { data: [{ status: "duplicate", cancel_at: "2027-01-10" }], error: null },
    });
    expect(await requestCancellation(dup.admin, { businessId: "biz" })).toEqual({ status: "duplicate", cancelAt: "2027-01-10" });
  });

  it("recusas do banco viram refused com o motivo; erro de rpc vira retry", async () => {
    for (const reason of ["not_active", "cancel_requested", "not_linked", "unknown_business"]) {
      const { admin } = fakeAdmin({
        request_subscription_cancellation: { data: [{ status: reason, cancel_at: null }], error: null },
      });
      expect(await requestCancellation(admin, { businessId: "biz" })).toEqual({ status: "refused", reason });
    }
    const { admin, calls } = fakeAdmin({
      request_subscription_cancellation: { data: null, error: { code: "XX000" } },
    });
    expect(await requestCancellation(admin, { businessId: "biz" })).toMatchObject({ status: "retry" });
    expect(calls[0]).toEqual({ name: "request_subscription_cancellation", args: { p_business_id: "biz" } });
    const empty = fakeAdmin({
      request_subscription_cancellation: { data: [], error: null },
    });
    expect(await requestCancellation(empty.admin, { businessId: "biz" })).toMatchObject({ status: "retry" });
  });
});

describe("revertCancellation (C4b-2)", () => {
  it("ok → reverted; recusas viram refused com o motivo", async () => {
    const { admin } = fakeAdmin({ revert_subscription_cancellation: { data: "ok", error: null } });
    expect(await revertCancellation(admin, { businessId: "biz" })).toEqual({ status: "reverted" });
    for (const reason of ["not_requested", "already_canceled", "unknown_business", "effectuation_in_progress"]) {
      const f = fakeAdmin({ revert_subscription_cancellation: { data: reason, error: null } });
      expect(await revertCancellation(f.admin, { businessId: "biz" })).toEqual({ status: "refused", reason });
    }
  });

  it("erro de rpc ou retorno sem texto vira retry", async () => {
    const { admin } = fakeAdmin({ revert_subscription_cancellation: { data: null, error: { code: "XX000" } } });
    expect(await revertCancellation(admin, { businessId: "biz" })).toMatchObject({ status: "retry" });
    const weird = fakeAdmin({ revert_subscription_cancellation: { data: 42, error: null } });
    expect(await revertCancellation(weird.admin, { businessId: "biz" })).toMatchObject({ status: "retry" });
  });
});
