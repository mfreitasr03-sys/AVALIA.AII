import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const process = vi.fn();
vi.mock("@/lib/billing/process-events", () => ({
  BILLING_PROVIDER: "asaas",
  processPendingBillingEvents: (...args: unknown[]) => process(...args),
}));

const { recoverBillingEvents } = await import("@/lib/billing/recover-events");

type Summary = { claimed: number; finished: number; failed: number; lost: number };
const s = (claimed: number, finished: number, failed = 0, lost = 0): Summary => ({ claimed, finished, failed, lost });

/** Admin falso: só a contagem da view billing_events_attention. */
function fakeAdmin(counts: Record<string, number> = {}, error: { code: string } | null = null) {
  const filters: [string, unknown][] = [];
  const admin = {
    from: (table: string) => {
      expect(table).toBe("billing_events_attention");
      const q = {
        select: () => q,
        eq: (col: string, val: unknown) => {
          filters.push([col, val]);
          if (col === "attention") return Promise.resolve({ count: counts[val as string] ?? 0, error });
          return q;
        },
      };
      return q;
    },
  };
  return { admin: admin as never, filters };
}
const provider = () => {
  throw new Error("não usado");
};

describe("recoverBillingEvents (C3d)", () => {
  beforeEach(() => process.mockReset());

  it("lote cheio e todo concluído: busca o próximo; para no lote incompleto", async () => {
    process.mockResolvedValueOnce(s(2, 2)).mockResolvedValueOnce(s(2, 2)).mockResolvedValueOnce(s(1, 1));
    const { admin } = fakeAdmin({ retrying: 1, exhausted: 2, reconciliation: 3 });
    const r = await recoverBillingEvents(admin, provider, { batch: 2 });
    expect(process).toHaveBeenCalledTimes(3);
    expect(process.mock.calls[0]![2]).toEqual({ limit: 2 });
    expect(r).toEqual({ claimed: 5, finished: 5, failed: 0, lost: 0, batches: 3, attention: { retrying: 1, exhausted: 2, reconciliation: 3 } });
  });

  it("lote com falha: para (o evento liberado não é reservado de novo na mesma execução)", async () => {
    process.mockResolvedValueOnce(s(2, 1, 1)).mockResolvedValue(s(2, 2));
    const r = await recoverBillingEvents(fakeAdmin().admin, provider, { batch: 2 });
    expect(process).toHaveBeenCalledTimes(1);
    expect(r).toMatchObject({ claimed: 2, finished: 1, failed: 1, batches: 1 });
  });

  it("reserva tomada por outro processador: para", async () => {
    process.mockResolvedValueOnce(s(2, 1, 0, 1)).mockResolvedValue(s(2, 2));
    expect((await recoverBillingEvents(fakeAdmin().admin, provider, { batch: 2 })).batches).toBe(1);
  });

  it("orçamento de tempo esgotado: para mesmo com lote cheio", async () => {
    let t = 0;
    process.mockImplementation(async () => {
      t += 30;
      return s(2, 2);
    });
    const r = await recoverBillingEvents(fakeAdmin().admin, provider, { batch: 2, budgetMs: 50, now: () => t });
    expect(r.batches).toBe(2);
  });

  it("fila vazia: um lote, contagens por categoria filtradas pelo provedor", async () => {
    process.mockResolvedValueOnce(s(0, 0));
    const { admin, filters } = fakeAdmin();
    const r = await recoverBillingEvents(admin, provider);
    expect(process.mock.calls[0]![2]).toEqual({ limit: 25 });
    expect(r).toMatchObject({ claimed: 0, batches: 1, attention: { retrying: 0, exhausted: 0, reconciliation: 0 } });
    expect(filters.filter(([c]) => c === "provider").every(([, v]) => v === "asaas")).toBe(true);
    expect(filters.filter(([c]) => c === "attention").map(([, v]) => v)).toEqual(["retrying", "exhausted", "reconciliation"]);
  });

  it("erro do processador ou da view: propaga (o job responde 500)", async () => {
    process.mockRejectedValueOnce(new Error("claim_billing_events: 08006"));
    await expect(recoverBillingEvents(fakeAdmin().admin, provider)).rejects.toThrow("claim_billing_events");
    process.mockResolvedValueOnce(s(0, 0));
    await expect(recoverBillingEvents(fakeAdmin({}, { code: "42501" }).admin, provider)).rejects.toThrow("billing_events_attention");
  });
});
