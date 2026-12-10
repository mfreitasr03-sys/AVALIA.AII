import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const { effectuateCancellation, resumePendingCancelEffectuations, addDays, spToday } = await import(
  "@/lib/billing/effectuate-cancellation"
);
import { BillingError, type BillingProvider } from "@/lib/billing/types";

function subscription(over: Record<string, unknown> = {}) {
  return {
    id: "sub_1",
    customerId: "cus_1",
    status: "active",
    amountCents: 2990,
    cycle: "monthly",
    method: "card",
    nextDueDate: "2027-02-10",
    endDate: null,
    externalReference: null,
    deleted: false,
    ...over,
  };
}

function charge(over: Record<string, unknown> = {}) {
  return {
    id: "pay_1",
    customerId: "cus_1",
    subscriptionId: "sub_1",
    status: "pending",
    amountCents: 2990,
    dueDate: "2027-01-10",
    paymentDate: null,
    method: "card",
    checkoutUrl: null,
    externalReference: null,
    deleted: false,
    ...over,
  };
}

function fakeProvider(over: Record<string, unknown> = {}) {
  const calls: { method: string; args: unknown[] }[] = [];
  const provider = {
    name: "fake",
    getSubscription: vi.fn(async () => subscription()),
    updateSubscription: vi.fn(async (_id: string, input: Record<string, unknown>) => subscription({ endDate: input.endDate ?? null })),
    cancelSubscription: vi.fn(async () => undefined),
    listSubscriptionCharges: vi.fn(async () => []),
    deleteCharge: vi.fn(async () => undefined),
    getCharge: vi.fn(async (id: string) => charge({ id })),
    restoreCharge: vi.fn(async (id: string) => charge({ id, deleted: false })),
    ...over,
  };
  for (const [method, fn] of Object.entries(provider)) {
    if (typeof fn === "function" && "mock" in (fn as object)) {
      const orig = fn as (...args: unknown[]) => unknown;
      (provider as Record<string, unknown>)[method] = (...args: unknown[]) => {
        calls.push({ method, args });
        return orig(...args);
      };
    }
  }
  return { provider: provider as unknown as BillingProvider, calls };
}

function fakeAdmin(claims: Record<string, unknown>, finishResult: string | { data: string; error: unknown } = "recorded") {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const admin = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      if (name === "claim_cancel_effectuation") {
        const row = claims[args.p_business_id as string];
        if (!row) throw new Error(`claim inesperado para ${String(args.p_business_id)}`);
        return { data: [row], error: null };
      }
      if (name === "finish_cancel_effectuation") {
        return typeof finishResult === "string" ? { data: finishResult, error: null } : finishResult;
      }
      throw new Error(`rpc inesperada ${name}`);
    },
  };
  return { admin: admin as never, calls };
}

function claimEffectuate(over: Record<string, unknown> = {}) {
  return {
    status: "ok",
    direction: "effectuate",
    provider_subscription_id: "sub_1",
    cancel_at: "2027-01-10",
    subscription_status: "active",
    token: "tok_1",
    detail: null,
    ...over,
  };
}

describe("addDays / spToday", () => {
  it("cancel_at − 1 atravessa mês e ano (virada de mês é o caso do endDate)", () => {
    expect(addDays("2027-01-10", -1)).toBe("2027-01-09");
    expect(addDays("2027-01-01", -1)).toBe("2026-12-31");
    expect(addDays("2027-03-01", -1)).toBe("2027-02-28");
    expect(addDays("2026-12-31", -1)).toBe("2026-12-30");
    expect(addDays("2027-01-09", 1)).toBe("2027-01-10");
  });

  it("spToday devolve a data civil de hoje em America/Sao_Paulo", () => {
    const expected = new Intl.DateTimeFormat("en-CA", {
      timeZone: "America/Sao_Paulo",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
    }).format(new Date());
    expect(spToday()).toBe(expected);
  });
});

describe("effectuateCancellation: direção effectuate (PUT)", () => {
  it("PUT endDate = cancel_at − 1, remove as futuras pendentes/vencidas, confirma por leitura → done", async () => {
    const { provider, calls } = fakeProvider({
      listSubscriptionCharges: vi.fn(async () => [
        charge({ id: "pay_futura", dueDate: "2027-01-10", status: "pending" }),
        charge({ id: "pay_futura_vencida", dueDate: "2027-02-10", status: "overdue" }),
        charge({ id: "pay_vigente", dueDate: "2026-12-10", status: "overdue" }),
        charge({ id: "pay_paga", dueDate: "2027-02-10", status: "confirmed" }),
        charge({ id: "pay_removida", dueDate: "2027-02-10", status: "pending", deleted: true }),
      ]),
      getSubscription: vi
        .fn()
        .mockResolvedValueOnce(subscription({ endDate: null }))
        .mockResolvedValueOnce(subscription({ endDate: "2027-01-09" })),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({ biz: claimEffectuate() });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done", direction: "effectuate" });
    expect(calls.filter((c) => c.method === "updateSubscription")[0]?.args).toEqual(["sub_1", { endDate: "2027-01-09" }]);
    const deleted = calls.filter((c) => c.method === "deleteCharge").map((c) => c.args[0]);
    expect(deleted).toEqual(["pay_futura", "pay_futura_vencida"]);
    const finish = rpcCalls.find((c) => c.name === "finish_cancel_effectuation");
    expect(finish?.args.p_outcome).toBe("done");
    const detail = finish?.args.p_detail as { deleted: { id: string }[] };
    expect(detail.deleted.map((d) => d.id)).toEqual(["pay_futura", "pay_futura_vencida"]);
    expect(calls.some((c) => c.method === "cancelSubscription")).toBe(false);
  });

  it("endDate já correto (< cancel_at) pula o PUT, mas ainda remove as futuras", async () => {
    const { provider, calls } = fakeProvider({
      getSubscription: vi.fn(async () => subscription({ endDate: "2027-01-05" })),
      listSubscriptionCharges: vi.fn(async () => [charge({ id: "pay_futura", dueDate: "2027-01-10" })]),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({ biz: claimEffectuate() });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done" });
    expect(calls.some((c) => c.method === "updateSubscription")).toBe(false);
    expect(calls.filter((c) => c.method === "deleteCharge").map((c) => c.args[0])).toEqual(["pay_futura"]);
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_detail).toMatchObject({
      end_date_already_set: true,
    });
  });

  it("cobrança que virou paga entre a lista e o DELETE (400) é tolerada como skipped", async () => {
    const { provider, calls } = fakeProvider({
      listSubscriptionCharges: vi.fn(async () => [charge({ id: "pay_futura", dueDate: "2027-01-10" })]),
      deleteCharge: vi.fn(async () => {
        throw new BillingError("invalid_action", "rejected", 400, ["invalid_action"]);
      }),
      getSubscription: vi
        .fn()
        .mockResolvedValueOnce(subscription({ endDate: null }))
        .mockResolvedValueOnce(subscription({ endDate: "2027-01-09" })),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({ biz: claimEffectuate() });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done" });
    const finish = rpcCalls.find((c) => c.name === "finish_cancel_effectuation");
    expect(finish?.args.p_outcome).toBe("done");
    expect(finish?.args.p_detail).toMatchObject({ skipped: [{ id: "pay_futura", reason: "invalid_action" }] });
    expect(calls.some((c) => c.method === "deleteCharge")).toBe(true);
  });

  it("provedor já sem a assinatura (404) → done, sem PUT nem deletes", async () => {
    const { provider, calls } = fakeProvider({
      getSubscription: vi.fn(async () => {
        throw new BillingError("não encontrada", "not_found", 404);
      }),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({ biz: claimEffectuate() });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done" });
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_detail).toMatchObject({
      provider_deleted: true,
    });
    expect(calls.some((c) => c.method === "updateSubscription" || c.method === "deleteCharge")).toBe(false);
  });

  it("assinatura expirada no provedor → done, mas as futuras ainda são removidas (D13)", async () => {
    const { provider, calls } = fakeProvider({
      getSubscription: vi.fn(async () => subscription({ status: "expired", endDate: "2027-01-09" })),
      listSubscriptionCharges: vi.fn(async () => [charge({ id: "pay_futura", dueDate: "2027-02-10" })]),
    });
    const { admin } = fakeAdmin({ biz: claimEffectuate() });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done" });
    expect(calls.some((c) => c.method === "updateSubscription")).toBe(false);
    expect(calls.filter((c) => c.method === "deleteCharge").map((c) => c.args[0])).toEqual(["pay_futura"]);
  });

  it("confirmação por leitura divergente (endDate nulo) → mismatch", async () => {
    const { provider } = fakeProvider({
      getSubscription: vi
        .fn()
        .mockResolvedValueOnce(subscription({ endDate: null }))
        .mockResolvedValueOnce(subscription({ endDate: null })),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({ biz: claimEffectuate() });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "pending" });
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_outcome).toBe("mismatch");
  });

  it("PUT incerto → uncertain; 5xx → unavailable", async () => {
    const uncertain = fakeProvider({
      updateSubscription: vi.fn(async () => {
        throw new BillingError("timeout", "uncertain");
      }),
    });
    const { admin, calls } = fakeAdmin({ biz: claimEffectuate() });
    await effectuateCancellation(admin, () => uncertain.provider, "biz");
    expect(calls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_outcome).toBe("uncertain");
    const down = fakeProvider({
      updateSubscription: vi.fn(async () => {
        throw new BillingError("5xx", "unavailable", 500);
      }),
    });
    const second = fakeAdmin({ biz: claimEffectuate() });
    await effectuateCancellation(second.admin, () => down.provider, "biz");
    expect(second.calls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_outcome).toBe("unavailable");
  });
});

describe("effectuateCancellation: caminho DELETE (M-1 / ciclo encerrado)", () => {
  it("assinatura já cancelada localmente (M-1) → DELETE, sem PUT", async () => {
    const { provider, calls } = fakeProvider({
      getSubscription: vi
        .fn()
        .mockResolvedValueOnce(subscription({ endDate: null }))
        .mockResolvedValueOnce(subscription({ status: "inactive", endDate: null })),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({
      biz: claimEffectuate({ subscription_status: "canceled" }),
    });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done" });
    expect(calls.some((c) => c.method === "cancelSubscription")).toBe(true);
    expect(calls.some((c) => c.method === "updateSubscription")).toBe(false);
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_detail).toMatchObject({
      method: "delete",
    });
  });

  it("cancel_at passado (ciclo pago encerrado) → DELETE", async () => {
    const { provider, calls } = fakeProvider({
      getSubscription: vi
        .fn()
        .mockResolvedValueOnce(subscription({ status: "active", endDate: null }))
        .mockResolvedValue(subscription({ status: "inactive", endDate: null })),
    });
    const { admin } = fakeAdmin({ biz: claimEffectuate({ cancel_at: "2000-01-01" }) });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done" });
    expect(calls.some((c) => c.method === "cancelSubscription")).toBe(true);
  });

  it("assinatura ainda ativa após o DELETE → mismatch", async () => {
    const { provider } = fakeProvider({
      getSubscription: vi.fn(async () => subscription({ status: "active", endDate: null })),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({
      biz: claimEffectuate({ subscription_status: "canceled" }),
    });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "pending" });
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_outcome).toBe("mismatch");
  });
});

describe("effectuateCancellation: direção cleanup", () => {
  it("limpa o endDate (PUT null), restaura as removidas, confirma por leitura → done, flag limpo", async () => {
    const { provider, calls } = fakeProvider({
      getSubscription: vi
        .fn()
        .mockResolvedValueOnce(subscription({ endDate: "2027-01-09" }))
        .mockResolvedValueOnce(subscription({ endDate: null })),
      getCharge: vi.fn(async (id: string) =>
        id === "pay_1" ? charge({ id, deleted: true }) : charge({ id, deleted: false }),
      ),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({
      biz: {
        status: "ok",
        direction: "cleanup",
        provider_subscription_id: "sub_1",
        cancel_at: null,
        subscription_status: "active",
        token: "tok_1",
        detail: { deleted: [{ id: "pay_1", due_date: "2027-01-10" }, { id: "pay_2", due_date: "2027-02-10" }] },
      },
    });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "done", direction: "cleanup" });
    expect(calls.filter((c) => c.method === "updateSubscription")[0]?.args).toEqual(["sub_1", { endDate: null }]);
    expect(calls.filter((c) => c.method === "restoreCharge").map((c) => c.args[0])).toEqual(["pay_1"]);
    const finish = rpcCalls.find((c) => c.name === "finish_cancel_effectuation");
    expect(finish?.args.p_outcome).toBe("done");
    expect(finish?.args.p_detail).toMatchObject({ restored: ["pay_1", "pay_2"], end_date_cleared: true });
  });

  it("provedor sem a assinatura (404) → mismatch, flag mantido", async () => {
    const { provider } = fakeProvider({
      getSubscription: vi.fn(async () => {
        throw new BillingError("não encontrada", "not_found", 404);
      }),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({
      biz: {
        status: "ok",
        direction: "cleanup",
        provider_subscription_id: "sub_1",
        cancel_at: null,
        subscription_status: "active",
        token: "tok_1",
        detail: { deleted: [] },
      },
    });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "pending" });
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_outcome).toBe("mismatch");
  });

  it("restore recusado e cobrança segue removida → mismatch", async () => {
    const { provider } = fakeProvider({
      getSubscription: vi.fn(async () => subscription({ endDate: null })),
      getCharge: vi.fn(async (id: string) => charge({ id, deleted: true })),
      restoreCharge: vi.fn(async () => {
        throw new BillingError("invalid_action", "rejected", 400, ["invalid_action"]);
      }),
    });
    const { admin, calls: rpcCalls } = fakeAdmin({
      biz: {
        status: "ok",
        direction: "cleanup",
        provider_subscription_id: "sub_1",
        cancel_at: null,
        subscription_status: "active",
        token: "tok_1",
        detail: { deleted: [{ id: "pay_1", due_date: "2027-01-10" }] },
      },
    });
    const result = await effectuateCancellation(admin, () => provider, "biz");
    expect(result).toMatchObject({ effectuate: "pending" });
    expect(rpcCalls.find((c) => c.name === "finish_cancel_effectuation")?.args.p_outcome).toBe("mismatch");
  });
});

describe("effectuateCancellation: claim/finish", () => {
  it("nothing → sem chamadas ao provedor nem finish", async () => {
    const { provider, calls } = fakeProvider();
    const { admin, calls: rpcCalls } = fakeAdmin({
      biz: { status: "nothing", direction: null, provider_subscription_id: null, cancel_at: null, subscription_status: null, token: null, detail: null },
    });
    expect(await effectuateCancellation(admin, () => provider, "biz")).toEqual({ effectuate: "nothing" });
    expect(calls).toEqual([]);
    expect(rpcCalls).toHaveLength(1);
  });

  it("in_progress → sem chamadas ao provedor nem finish", async () => {
    const { provider } = fakeProvider();
    const { admin } = fakeAdmin({
      biz: { status: "in_progress", direction: null, provider_subscription_id: null, cancel_at: null, subscription_status: null, token: null, detail: null },
    });
    expect(await effectuateCancellation(admin, () => provider, "biz")).toEqual({ effectuate: "in_progress" });
  });

  it("erro no claim → pending; finish 'lost' → pending", async () => {
    const { provider } = fakeProvider();
    const failing = {
      rpc: async () => {
        throw new Error("banco fora");
      },
    };
    expect(await effectuateCancellation(failing as never, () => provider, "biz")).toMatchObject({ effectuate: "pending" });
    const { admin } = fakeAdmin({ biz: claimEffectuate() }, "lost");
    expect(await effectuateCancellation(admin, () => provider, "biz")).toMatchObject({ effectuate: "pending" });
  });
});

describe("resumePendingCancelEffectuations", () => {
  function resumeAdmin(effectuateRows: { business_id: string; updated_at: string }[], cleanupRows: { business_id: string; updated_at: string }[], opsRows: { business_id: string }[] = []) {
    const calls: { method: string; args: unknown[]; table?: string }[] = [];
    let limitCalls = 0;
    const chainFor = (table: string) => {
      const chain: Record<string, unknown> = {};
      for (const m of ["select", "not", "is", "in", "lte", "order", "eq", "gte"]) {
        chain[m] = (...args: unknown[]) => {
          calls.push({ method: m, args, table });
          return chain;
        };
      }
      chain.limit = (...args: unknown[]) => {
        calls.push({ method: "limit", args, table });
        limitCalls += 1;
        return Promise.resolve({ data: limitCalls === 1 ? effectuateRows : cleanupRows, error: null });
      };
      chain.then = (resolve: (v: unknown) => void) => resolve({ data: opsRows, error: null });
      return chain;
    };
    const admin = {
      from: (table: string) => {
        calls.push({ method: "from", args: [table] });
        return chainFor(table);
      },
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push({ method: "rpc", args: [name, args] });
        if (name === "claim_cancel_effectuation") {
          return {
            data: [
              {
                status: "ok",
                direction: "effectuate",
                provider_subscription_id: "sub_1",
                cancel_at: "2027-01-10",
                subscription_status: "active",
                token: "tok",
                detail: null,
              },
            ],
            error: null,
          };
        }
        return { data: "recorded", error: null };
      },
    };
    return { admin: admin as never, calls };
  }

  const T0 = Date.parse("2026-12-10T15:00:00.000Z");
  const iso = (ms: number) => new Date(ms).toISOString();

  it("seleção: effectuate + cleanup, status active/past_due/canceled, idade mínima, teto e throttle de mismatch", async () => {
    const { provider } = fakeProvider({
      getSubscription: vi.fn(async () => subscription({ endDate: "2027-01-09" })),
    });
    const { admin, calls } = resumeAdmin(
      [{ business_id: "a", updated_at: iso(T0 - 10 * 60_000) }],
      [{ business_id: "b", updated_at: iso(T0 - 9 * 60_000) }],
      [{ business_id: "b" }],
    );
    const r = await resumePendingCancelEffectuations(admin, () => provider, { now: () => T0 });
    // b tem mismatch recente (24 h) → pulado; só a é processada.
    expect(r).toEqual({ selected: 1, done: 1, pending: 0, nothing: 0, inProgress: 0, errors: 0 });
    const froms = calls.filter((c) => c.method === "from").map((c) => c.args?.[0]);
    expect(froms).toEqual(["subscriptions", "subscriptions", "subscription_cancellation_ops"]);
    const ins = calls.filter((c) => c.method === "in");
    expect(ins[0]?.args).toEqual(["status", ["active", "past_due", "canceled"]]);
    const ltes = calls.filter((c) => c.method === "lte");
    expect(ltes[0]?.args).toEqual(["updated_at", iso(T0 - 5 * 60_000)]);
    const limits = calls.filter((c) => c.method === "limit");
    expect(limits.map((c) => c.args?.[0])).toEqual([10, 10]);
    const rpcs = calls.filter((c) => c.method === "rpc").map((c) => (c.args as unknown[])[1]);
    expect(rpcs).toHaveLength(2); // claim + finish de 'a'
  });

  it("provedor não configurado → erro antes de qualquer seleção", async () => {
    const { admin, calls } = resumeAdmin([], []);
    const provider = () => {
      throw new Error("Asaas não configurado");
    };
    await expect(resumePendingCancelEffectuations(admin, provider as never, { now: () => T0 })).rejects.toThrow(
      "Asaas não configurado",
    );
    expect(calls.filter((c) => c.method === "from")).toHaveLength(0);
  });
});
