import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const reconcile = vi.fn();
vi.mock("@/lib/billing/pack-purchase", () => ({
  reconcilePackPurchase: (...args: unknown[]) => reconcile(...args),
}));

const { resumeUnconfirmedPackPurchases, PACK_PURCHASE_RESUME_BATCH, PACK_PURCHASE_RESUME_MIN_AGE_MS } = await import(
  "@/lib/billing/resume-pack-purchases"
);

const T0 = Date.parse("2026-12-07T15:00:00.000Z");
const iso = (ms: number) => new Date(ms).toISOString();

/** Admin falso: registra a cadeia de filtros de pack_purchases e resolve em limit(). */
function fakeAdmin(rows: { id: string }[] = [], error: { code: string } | null = null) {
  const calls: { method: string; args: unknown[] }[] = [];
  const chain: Record<string, unknown> = {};
  for (const m of ["select", "eq", "is", "not", "or", "lte", "order"]) {
    chain[m] = (...args: unknown[]) => {
      calls.push({ method: m, args });
      return chain;
    };
  }
  chain.limit = (...args: unknown[]) => {
    calls.push({ method: "limit", args });
    return Promise.resolve({ data: rows, error });
  };
  const admin = {
    from: (table: string) => {
      calls.push({ method: "from", args: [table] });
      return chain;
    },
  };
  return { admin: admin as never, calls };
}
const provider = () => {
  throw new Error("não usado (reconcilePackPurchase está mockado)");
};
const call = (calls: { method: string; args: unknown[] }[], method: string) => calls.find((c) => c.method === method);

describe("resumeUnconfirmedPackPurchases (C4e)", () => {
  beforeEach(() => reconcile.mockReset());

  it("seleção: só compras com criação incerta retomável — pending, sem cobrança, com marcador antigo e sem reserva vigente", async () => {
    const { admin, calls } = fakeAdmin([]);
    const r = await resumeUnconfirmedPackPurchases(admin, provider, { now: () => T0 });
    expect(call(calls, "from")?.args).toEqual(["pack_purchases"]);
    expect(call(calls, "select")?.args).toEqual(["id"]);
    expect(call(calls, "eq")?.args).toEqual(["status", "pending"]);
    expect(call(calls, "is")?.args).toEqual(["provider_charge_id", null]);
    // Sem marcador = tentativa que ainda não chamou o provedor (ou já conciliada manualmente): fora.
    expect(call(calls, "not")?.args).toEqual(["charge_create_started_at", "is", null]);
    expect(calls.filter((c) => c.method === "lte").map((c) => c.args)).toEqual([["charge_create_started_at", iso(T0 - PACK_PURCHASE_RESUME_MIN_AGE_MS)]]);
    expect(call(calls, "or")?.args).toEqual([`purchase_locked_until.is.null,purchase_locked_until.lte.${iso(T0)}`]);
    expect(call(calls, "order")?.args).toEqual(["charge_create_started_at", { ascending: true }]);
    expect(call(calls, "limit")?.args).toEqual([PACK_PURCHASE_RESUME_BATCH]);
    expect(reconcile).not.toHaveBeenCalled();
    expect(r).toEqual({ selected: 0, linked: 0, alreadyCharged: 0, unconfirmed: 0, inProgress: 0, nothing: 0, conflicts: 0, errors: 0 });
  });

  it("processa cada selecionada na ordem e soma por resultado (retry conta como erro)", async () => {
    const rows = [{ id: "a" }, { id: "b" }, { id: "c" }, { id: "d" }, { id: "e" }, { id: "f" }, { id: "g" }];
    reconcile
      .mockResolvedValueOnce({ status: "linked" })
      .mockResolvedValueOnce({ status: "already_charged" })
      .mockResolvedValueOnce({ status: "unconfirmed" })
      .mockResolvedValueOnce({ status: "in_progress" })
      .mockResolvedValueOnce({ status: "nothing" })
      .mockResolvedValueOnce({ status: "conflict" })
      .mockResolvedValueOnce({ status: "retry" });
    const { admin } = fakeAdmin(rows);
    const r = await resumeUnconfirmedPackPurchases(admin, provider, { now: () => T0 });
    expect(reconcile.mock.calls.map((c) => c[2])).toEqual(["a", "b", "c", "d", "e", "f", "g"]);
    expect(reconcile.mock.calls[0]![0]).toBe(admin);
    expect(reconcile.mock.calls[0]![1]).toBe(provider);
    expect(r).toEqual({ selected: 7, linked: 1, alreadyCharged: 1, unconfirmed: 1, inProgress: 1, nothing: 1, conflicts: 1, errors: 1 });
  });

  it("exceção inesperada de uma reconciliação não aborta as demais", async () => {
    reconcile.mockRejectedValueOnce(new Error("boom")).mockResolvedValueOnce({ status: "linked" });
    const { admin } = fakeAdmin([{ id: "a" }, { id: "b" }]);
    const r = await resumeUnconfirmedPackPurchases(admin, provider, { now: () => T0 });
    expect(reconcile).toHaveBeenCalledTimes(2);
    expect(r).toMatchObject({ selected: 2, errors: 1, linked: 1 });
  });

  it("teto por execução e orçamento: para no limite e no prazo, o resto fica para a próxima", async () => {
    reconcile.mockResolvedValue({ status: "linked" });
    const { admin, calls } = fakeAdmin([{ id: "a" }, { id: "b" }]);
    const r = await resumeUnconfirmedPackPurchases(admin, provider, { limit: 2, now: () => T0 });
    expect(call(calls, "limit")?.args).toEqual([2]);
    expect(r).toMatchObject({ selected: 2, linked: 2 });

    let t = T0;
    const timed = fakeAdmin([{ id: "a" }, { id: "b" }, { id: "c" }]);
    const r2 = await resumeUnconfirmedPackPurchases(timed.admin, provider, {
      budgetMs: 1_000,
      now: () => (t += 2_000),
    });
    expect(r2.selected).toBe(3);
    expect(r2.linked).toBe(1); // estourou o orçamento depois da primeira
  });

  it("erro na seleção propaga (a rota responde 500, sem efeito colateral)", async () => {
    const { admin } = fakeAdmin([], { code: "08006" });
    await expect(resumeUnconfirmedPackPurchases(admin, provider, { now: () => T0 })).rejects.toThrow("pack_purchases: 08006");
    expect(reconcile).not.toHaveBeenCalled();
  });
});
