import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const sync = vi.fn();
vi.mock("@/lib/billing/plan-change", () => ({
  syncPlanChange: (...args: unknown[]) => sync(...args),
}));

const { resumePendingPlanChangeSyncs, PLAN_CHANGE_SYNC_BATCH, PLAN_CHANGE_SYNC_MIN_AGE_MS } = await import(
  "@/lib/billing/resume-plan-change-sync"
);

const T0 = Date.parse("2026-12-07T15:00:00.000Z");
const iso = (ms: number) => new Date(ms).toISOString();

/** Admin falso: registra a cadeia de filtros de subscription_plan_changes e resolve em limit(). */
function fakeAdmin(rows: { id: string }[] = [], error: { code: string } | null = null) {
  const calls: { method: string; args: unknown[] }[] = [];
  const chain: Record<string, unknown> = {};
  for (const m of ["select", "eq", "in", "or", "lte", "order"]) {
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
  throw new Error("não usado (syncPlanChange está mockado)");
};
const call = (calls: { method: string; args: unknown[] }[], method: string) => calls.find((c) => c.method === method);

describe("resumePendingPlanChangeSyncs (C4b-1, E3)", () => {
  beforeEach(() => sync.mockReset());

  it("seleção: só pendentes retomáveis — sync_state pending, status abertos, sem reserva vigente, sem atividade recente", async () => {
    const { admin, calls } = fakeAdmin([]);
    const r = await resumePendingPlanChangeSyncs(admin, provider, { now: () => T0 });
    expect(call(calls, "from")?.args).toEqual(["subscription_plan_changes"]);
    expect(call(calls, "select")?.args).toEqual(["id"]);
    // 'done' (concluída: no-op) e 'failed' (recusa definitiva: recuperação manual) ficam fora da seleção.
    expect(call(calls, "eq")?.args).toEqual(["sync_state", "pending"]);
    expect(call(calls, "in")?.args).toEqual(["status", ["requested", "synced", "reverting", "applied"]]);
    expect(call(calls, "or")?.args).toEqual([`sync_locked_until.is.null,sync_locked_until.lte.${iso(T0)}`]);
    expect(call(calls, "lte")?.args).toEqual(["updated_at", iso(T0 - PLAN_CHANGE_SYNC_MIN_AGE_MS)]);
    expect(call(calls, "order")?.args).toEqual(["updated_at", { ascending: true }]);
    expect(call(calls, "limit")?.args).toEqual([PLAN_CHANGE_SYNC_BATCH]);
    expect(sync).not.toHaveBeenCalled();
    expect(r).toEqual({ selected: 0, done: 0, pending: 0, failed: 0, inProgress: 0, quarantine: 0, nothing: 0, errors: 0 });
  });

  it("processa cada selecionado na ordem e soma por resultado", async () => {
    const rows = [{ id: "a" }, { id: "b" }, { id: "c" }, { id: "d" }, { id: "e" }, { id: "f" }];
    sync
      .mockResolvedValueOnce({ sync: "done" })
      .mockResolvedValueOnce({ sync: "pending", reason: "uncertain" })
      .mockResolvedValueOnce({ sync: "failed", reason: "refused" })
      .mockResolvedValueOnce({ sync: "in_progress" })
      .mockResolvedValueOnce({ sync: "quarantine" })
      .mockResolvedValueOnce({ sync: "nothing" });
    const { admin } = fakeAdmin(rows);
    const r = await resumePendingPlanChangeSyncs(admin, provider, { now: () => T0 });
    expect(sync.mock.calls.map((c) => c[2])).toEqual(["a", "b", "c", "d", "e", "f"]);
    expect(sync.mock.calls[0]![0]).toBe(admin);
    expect(sync.mock.calls[0]![1]).toBe(provider);
    expect(r).toEqual({ selected: 6, done: 1, pending: 1, failed: 1, inProgress: 1, quarantine: 1, nothing: 1, errors: 0 });
  });

  it("exceção inesperada de uma sync não aborta as demais", async () => {
    sync.mockRejectedValueOnce(new Error("boom")).mockResolvedValueOnce({ sync: "done" });
    const { admin } = fakeAdmin([{ id: "a" }, { id: "b" }]);
    const r = await resumePendingPlanChangeSyncs(admin, provider, { now: () => T0 });
    expect(sync).toHaveBeenCalledTimes(2);
    expect(r).toMatchObject({ selected: 2, errors: 1, done: 1 });
  });

  it("teto por execução: limit configurável chega à seleção", async () => {
    sync.mockResolvedValue({ sync: "done" });
    const { admin, calls } = fakeAdmin([{ id: "a" }, { id: "b" }]);
    const r = await resumePendingPlanChangeSyncs(admin, provider, { limit: 2, now: () => T0 });
    expect(call(calls, "limit")?.args).toEqual([2]);
    expect(r).toMatchObject({ selected: 2, done: 2 });
  });

  it("orçamento de tempo esgotado: para e deixa o restante para a próxima execução", async () => {
    let calls = 0;
    const now = () => (calls++ === 0 ? T0 : T0 + 60_000);
    sync.mockResolvedValue({ sync: "done" });
    const { admin } = fakeAdmin([{ id: "a" }, { id: "b" }, { id: "c" }]);
    const r = await resumePendingPlanChangeSyncs(admin, provider, { budgetMs: 40_000, now });
    expect(sync).toHaveBeenCalledTimes(1);
    expect(r).toMatchObject({ selected: 3, done: 1 });
  });

  it("erro na seleção: propaga (o job responde 500)", async () => {
    const { admin } = fakeAdmin([], { code: "42501" });
    await expect(resumePendingPlanChangeSyncs(admin, provider, { now: () => T0 })).rejects.toThrow("subscription_plan_changes: 42501");
    expect(sync).not.toHaveBeenCalled();
  });
});
