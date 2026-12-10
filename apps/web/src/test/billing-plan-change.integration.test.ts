// Troca de plano agendada (C4b-1) de ponta a ponta: requestPlanChange/revertPlanChange → funções SQL → cliente Asaas
// real (asaas.ts) contra um Asaas simulado → webhook da C3c → apply_payment_event.
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { NextRequest } from "next/server";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL;
const SUPABASE_URL = "http://supabase.test";
const ASAAS_ORIGIN = "https://api-sandbox.asaas.com";
const TOKEN = "token-do-webhook-asaas-com-mais-de-32-caracteres";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  ASAAS_API_KEY: "$aact_hmlg_chave-de-teste",
  ASAAS_BASE_URL: `${ASAAS_ORIGIN}/v3`,
  ASAAS_WEBHOOK_TOKEN: TOKEN,
});

let pool: Pool;

// ---------------------------------------------------------------- Asaas simulado
type Sub = { id: string; customer: string; value: number; billingType: string; nextDueDate: string };
type Charge = { id: string; subscription: string; customer: string; value: number; dueDate: string; status: "PENDING" | "RECEIVED" | "CONFIRMED" | "OVERDUE" };
const asaas = {
  subs: new Map<string, Sub>(),
  charges: [] as Charge[],
  puts: [] as { id: string; value: number; updatePendingPayments: boolean }[],
  /** Próximo PUT: falha antes de aplicar (fail) ou aplica e perde a resposta (lose). */
  putFault: null as null | "fail" | "lose",
};

function asaasHandler(url: URL, init?: RequestInit): Response {
  const path = url.pathname.replace(/^\/v3/, "");
  const method = init?.method ?? "GET";
  const subDto = (s: Sub) => ({ object: "subscription", id: s.id, customer: s.customer, status: "ACTIVE", value: s.value, cycle: "MONTHLY",
    billingType: s.billingType, nextDueDate: s.nextDueDate, deleted: false });
  const payments = path.match(/^\/subscriptions\/([^/]+)\/payments$/);
  if (payments && method === "GET") {
    const data = asaas.charges.filter((c) => c.subscription === payments[1]).map((c) => ({
      object: "payment", id: c.id, customer: c.customer, subscription: c.subscription, status: c.status, value: c.value,
      dueDate: c.dueDate, billingType: "PIX", invoiceUrl: `https://sandbox.asaas.com/i/${c.id}`, deleted: false,
    }));
    return Response.json({ object: "list", hasMore: false, totalCount: data.length, limit: 100, offset: 0, data });
  }
  const one = path.match(/^\/subscriptions\/([^/]+)$/);
  if (one) {
    const s = asaas.subs.get(one[1]!);
    if (!s) return new Response("Not found", { status: 404 });
    if (method === "PUT") {
      const fault = asaas.putFault;
      asaas.putFault = null;
      if (fault === "fail") throw new TypeError("fetch failed (simulado, antes de aplicar)");
      const body = JSON.parse(String(init?.body)) as { value?: number; updatePendingPayments?: boolean };
      asaas.puts.push({ id: s.id, value: body.value!, updatePendingPayments: Boolean(body.updatePendingPayments) });
      if (body.value !== undefined) {
        s.value = body.value;
        // Asaas: só cobranças ainda pendentes são atualizadas; pagas nunca mudam.
        if (body.updatePendingPayments) for (const c of asaas.charges) if (c.subscription === s.id && (c.status === "PENDING" || c.status === "OVERDUE")) c.value = body.value;
      }
      if (fault === "lose") throw new TypeError("fetch failed (simulado, resposta perdida após aplicar)");
      return Response.json(subDto(s));
    }
    return Response.json(subDto(s));
  }
  return new Response("Not found", { status: 404 });
}

// ---------------------------------------------------------------- utilitários
async function sql<T extends Record<string, unknown> = Record<string, unknown>>(text: string, values: unknown[] = []) {
  return (await pool.query<T>(text, values)).rows;
}
function spDate(offsetDays: number, months = 0): string {
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
  const d = new Date(`${today}T12:00:00Z`);
  d.setUTCDate(d.getUTCDate() + offsetDays);
  if (months) {
    // setUTCMonth estoura o dia para o mês seguinte (30/11 + 3 meses → 02/03, não 28/02);
    // travar no último dia do mês-alvo para o ciclo continuar mensal exato (E7: 10/12/2026).
    const day = d.getUTCDate();
    d.setUTCDate(1);
    d.setUTCMonth(d.getUTCMonth() + months);
    d.setUTCDate(Math.min(day, new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).getUTCDate()));
  }
  return d.toISOString().slice(0, 10);
}
const D0 = spDate(-10); // início do ciclo vigente
const D1 = spDate(-10, 1); // próxima cobrança (fim do ciclo vigente)
const D2 = spDate(-10, 2);
const D3 = spDate(-10, 3);

let n = 0;
/** Negócio ativo no plano dado, com assinatura vinculada e cobranças: ciclo vigente pago, próximas pendentes. */
async function activeBusiness(plan: "essencial" | "profissional", opts: { billingType?: string; prepaidNext?: boolean } = {}) {
  const k = ++n;
  const owner = `00000000-0000-0000-0000-0000c4b1${String(k).padStart(4, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão C4b ${k}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  const biz = b!.id;
  const subId = `sub_c4b_${k}`;
  const cus = `cus_c4b_${k}`;
  const value = plan === "essencial" ? 29.9 : 59.9;
  await sql(
    `insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at)
     values ($1, 'asaas', $2, $3, $4, 'active', now())`,
    [biz, plan, cus, subId],
  );
  await sql(
    `update subscriptions set status = 'active', plan = $2, billing_provider = 'asaas', provider_customer_id = $3, provider_subscription_id = $4,
            current_period_start = sp_midnight($5::date), current_period_end = sp_midnight($6::date)
      where business_id = $1`,
    [biz, plan, cus, subId, D0, D1],
  );
  asaas.subs.set(subId, { id: subId, customer: cus, value, billingType: opts.billingType ?? "PIX", nextDueDate: D1 });
  asaas.charges.push(
    { id: `pay_${k}_0`, subscription: subId, customer: cus, value, dueDate: D0, status: "RECEIVED" },
    { id: `pay_${k}_1`, subscription: subId, customer: cus, value, dueDate: D1, status: opts.prepaidNext ? "RECEIVED" : "PENDING" },
    { id: `pay_${k}_2`, subscription: subId, customer: cus, value, dueDate: D2, status: "PENDING" },
    { id: `pay_${k}_3`, subscription: subId, customer: cus, value, dueDate: D3, status: "PENDING" },
  );
  return { biz, subId, cus, k };
}
const charge = (id: string) => asaas.charges.find((c) => c.id === id)!;
async function sub(biz: string) {
  const [s] = await sql<{ plan: string; pending_plan: string | null; status: string }>("select plan, pending_plan, status from subscriptions where business_id = $1", [biz]);
  return s!;
}
async function change(id: string) {
  const [c] = await sql<{ status: string; sync_state: string; sync_attempts: number; direction: string; confirmed_at: Date | null }>(
    "select status, sync_state, sync_attempts, direction, confirmed_at from subscription_plan_changes where id = $1",
    [id],
  );
  return c!;
}
async function ops(id: string) {
  return sql<{ kind: string; target_cents: number; outcome: string }>("select kind, target_cents, outcome from subscription_plan_change_ops where change_id = $1 order by id", [id]);
}
async function svc() {
  const m = await import("@/lib/billing/plan-change");
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const { getBillingProvider } = await import("@/lib/billing");
  const admin = createAdminClient();
  const provider = () => getBillingProvider();
  return {
    request: (biz: string, plan: "essencial" | "profissional", confirmUpgrade = false) => m.requestPlanChange(admin, provider, { businessId: biz, plan, confirmUpgrade }),
    revert: (biz: string, changeId: string) => m.revertPlanChange(admin, provider, { businessId: biz, changeId }),
    sync: (changeId: string) => m.syncPlanChange(admin, provider, changeId),
  };
}
async function pay(biz: { cus: string; subId: string }, chargeId: string, eventId: string) {
  const c = charge(chargeId);
  c.status = "RECEIVED";
  const { POST } = await import("@/app/api/webhooks/asaas/route");
  const res = await POST(new NextRequest("https://app.avalia.test/api/webhooks/asaas", {
    method: "POST",
    headers: { "content-type": "application/json", "asaas-access-token": TOKEN },
    body: JSON.stringify({ id: eventId, event: "PAYMENT_RECEIVED", dateCreated: "2026-12-05 10:00:00",
      payment: { object: "payment", id: c.id, customer: biz.cus, subscription: biz.subId, value: c.value, billingType: "PIX",
        status: "RECEIVED", dueDate: c.dueDate, originalDueDate: c.dueDate } }),
  }));
  return (await res.json()) as { result: string | null };
}

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("troca de plano agendada (C4b-1)", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) return fakeSupabase(input, init);
      if (url.origin === ASAAS_ORIGIN) return asaasHandler(url, init);
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;
    await sql("update webhook_events set attempts = billing_event_max_attempts() where provider = 'asaas' and processed_at is null");
  });
  beforeEach(() => {
    asaas.putFault = null;
  });
  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("upgrade sem confirmação é recusado: nada gravado, nada enviado ao Asaas", async () => {
    const b = await activeBusiness("essencial");
    const puts = asaas.puts.length;
    expect(await (await svc()).request(b.biz, "profissional", false)).toEqual({ status: "refused", reason: "confirmation_required" });
    expect(asaas.puts.length).toBe(puts);
    expect((await sub(b.biz)).pending_plan).toBeNull();
  });

  it("downgrade: registrado e sincronizado só nas cobranças pendentes; plano muda apenas com o pagamento do novo valor", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    expect(res).toMatchObject({ status: "scheduled", sync: "done" });
    if (res.status !== "scheduled") return;
    expect(await change(res.changeId)).toMatchObject({ status: "synced", sync_state: "done", direction: "downgrade" });
    expect(asaas.puts.at(-1)).toEqual({ id: b.subId, value: 29.9, updatePendingPayments: true });
    expect(charge(`pay_${b.k}_0`).value).toBe(59.9); // cobrança paga não é alterada
    expect([1, 2, 3].map((i) => charge(`pay_${b.k}_${i}`).value)).toEqual([29.9, 29.9, 29.9]);
    expect(await sub(b.biz)).toMatchObject({ plan: "profissional", pending_plan: "essencial" }); // ainda não vigente

    expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_${b.k}_1`)).result).toBe("applied");
    expect(await sub(b.biz)).toMatchObject({ plan: "essencial", pending_plan: null });
    expect((await change(res.changeId)).status).toBe("applied");
    const [g] = await sql<{ quantity: number }>(
      "select g.quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1",
      [`pay_${b.k}_1`],
    );
    expect(g!.quantity).toBe(20);
  });

  it("upgrade confirmado com o próximo ciclo já pago: cobrança paga intacta; vale no ciclo seguinte", async () => {
    const b = await activeBusiness("essencial", { prepaidNext: true });
    const s = await svc();
    const res = await s.request(b.biz, "profissional", true);
    expect(res).toMatchObject({ status: "scheduled", sync: "done" });
    if (res.status !== "scheduled") return;
    expect(await change(res.changeId)).toMatchObject({ direction: "upgrade", status: "synced" });
    expect((await change(res.changeId)).confirmed_at).not.toBeNull();
    expect(charge(`pay_${b.k}_1`).value).toBe(29.9); // já paga: não muda
    expect(charge(`pay_${b.k}_2`).value).toBe(59.9);

    // pagamento do ciclo já pago (valor antigo) chega: plano atual continua, pending_plan mantido
    expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_${b.k}_1`)).result).toBe("applied");
    expect(await sub(b.biz)).toMatchObject({ plan: "essencial", pending_plan: "profissional" });
    expect((await change(res.changeId)).status).toBe("synced");
    // ciclo seguinte com o novo valor: aí o upgrade entra em vigor
    expect((await pay(b, `pay_${b.k}_2`, `evt_c4b_${b.k}_2`)).result).toBe("applied");
    expect(await sub(b.biz)).toMatchObject({ plan: "profissional", pending_plan: null });
    expect((await change(res.changeId)).status).toBe("applied");
  });

  it("repetição da mesma solicitação: duplicate, sem nova operação no Asaas", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const first = await s.request(b.biz, "essencial");
    const puts = asaas.puts.length;
    const again = await s.request(b.biz, "essencial");
    expect(again).toMatchObject({ status: "duplicate", sync: "nothing" });
    if (first.status !== "scheduled" || again.status !== "duplicate") return;
    expect(again.changeId).toBe(first.changeId);
    expect(asaas.puts.length).toBe(puts);
    expect(await ops(first.changeId)).toHaveLength(1);
  });

  it("duas solicitações concorrentes: um único pedido, um único PUT, estado consistente", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const puts = asaas.puts.length;
    const results = await Promise.all([s.request(b.biz, "essencial"), s.request(b.biz, "essencial")]);
    expect(results.map((r) => r.status).sort()).toEqual(["duplicate", "scheduled"]);
    const [cnt] = await sql<{ n: number }>("select count(*)::int as n from subscription_plan_changes where business_id = $1", [b.biz]);
    expect(cnt!.n).toBe(1);
    expect(asaas.puts.length).toBe(puts + 1);
    expect((await sub(b.biz)).pending_plan).toBe("essencial");
  });

  it("timeout antes de aplicar: não é sucesso (pendente); repetição segura confirma", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    asaas.putFault = "fail";
    const res = await s.request(b.biz, "essencial");
    expect(res).toMatchObject({ status: "scheduled", sync: "pending" });
    if (res.status !== "scheduled") return;
    expect(await change(res.changeId)).toMatchObject({ status: "requested", sync_state: "pending" });
    expect(charge(`pay_${b.k}_1`).value).toBe(59.9);
    expect((await ops(res.changeId)).map((o) => o.outcome)).toEqual(["uncertain"]);
    expect(await s.sync(res.changeId)).toEqual({ sync: "done" });
    expect(await change(res.changeId)).toMatchObject({ status: "synced", sync_state: "done", sync_attempts: 2 });
    expect(charge(`pay_${b.k}_1`).value).toBe(29.9);
    expect(await s.sync(res.changeId)).toEqual({ sync: "nothing" }); // nada a repetir
  });

  it("resposta perdida após aplicar: só vira sucesso pela leitura de confirmação no Asaas", async () => {
    const b = await activeBusiness("profissional");
    asaas.putFault = "lose";
    const res = await (await svc()).request(b.biz, "essencial");
    expect(res).toMatchObject({ status: "scheduled", sync: "done" });
    if (res.status !== "scheduled") return;
    expect((await ops(res.changeId)).map((o) => o.outcome)).toEqual(["done"]);
  });

  it("reversão antes do pagamento do novo valor: volta o valor anterior e limpa o pending_plan", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    const rev = await s.revert(b.biz, res.changeId);
    expect(rev).toMatchObject({ status: "reverting", sync: "done" });
    expect((await change(res.changeId)).status).toBe("reverted");
    expect(asaas.subs.get(b.subId)!.value).toBe(59.9);
    expect([1, 2, 3].map((i) => charge(`pay_${b.k}_${i}`).value)).toEqual([59.9, 59.9, 59.9]);
    expect(await sub(b.biz)).toMatchObject({ plan: "profissional", pending_plan: null });
    expect((await ops(res.changeId)).map((o) => o.kind)).toEqual(["apply", "revert"]);
  });

  it("reversão recusada depois do pagamento do novo valor (no Asaas, mesmo antes do evento chegar)", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    charge(`pay_${b.k}_1`).status = "RECEIVED"; // pago no Asaas; webhook ainda não processado
    const puts = asaas.puts.length;
    expect(await s.revert(b.biz, res.changeId)).toEqual({ status: "refused", reason: "new_value_paid" });
    expect(asaas.puts.length).toBe(puts);
    expect((await sub(b.biz)).pending_plan).toBe("essencial");
    // depois que o pagamento é aplicado, o pedido vira applied e também não pode ser revertido
    expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_${b.k}_rev`)).result).toBe("applied");
    expect(await s.revert(b.biz, res.changeId)).toEqual({ status: "refused", reason: "already_applied" });
  });

  it("correção: reversão com timeout preserva pending_plan; pagamento do novo valor é aplicado com franquia e o valor é ressincronizado", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    asaas.putFault = "fail";
    expect(await s.revert(b.biz, res.changeId)).toMatchObject({ status: "reverting", sync: "pending" });
    expect(await sub(b.biz)).toMatchObject({ plan: "profissional", pending_plan: "essencial" }); // preservado
    expect((await change(res.changeId)).status).toBe("reverting");

    expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_fix1_${b.k}`)).result).toBe("applied"); // não reconcile_unexpected_plan
    expect(await sub(b.biz)).toMatchObject({ plan: "essencial", pending_plan: null });
    expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "pending" });
    const [g] = await sql<{ n: number }>(
      "select count(*)::int as n from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1",
      [`pay_${b.k}_1`],
    );
    expect(g!.n).toBe(1);
    expect(await s.sync(res.changeId)).toEqual({ sync: "quarantine" }); // reversão incerta há menos de 1 hora
    await sql("update subscription_plan_change_ops set created_at = now() - interval '61 minutes' where change_id = $1 and kind = 'revert'", [res.changeId]);
    expect(await s.sync(res.changeId)).toEqual({ sync: "done" });
    expect(asaas.subs.get(b.subId)!.value).toBe(29.9);
    expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "done" });
  });

  it("correção: PUT antigo da reversão aplicado no Asaas DEPOIS do pagamento → nova sincronização restaura o valor do plano aplicado", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    const orig = globalThis.fetch;
    let held = false;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (!held && url.origin === ASAAS_ORIGIN && init?.method === "PUT") {
        held = true;
        await gate; // PUT do valor antigo em trânsito
      }
      return orig(input, init);
    }) as typeof fetch;
    let revert;
    try {
      revert = s.revert(b.biz, res.changeId);
      while (!held) await new Promise((r) => setTimeout(r, 5));
      // pagamento do novo valor confirmado enquanto o PUT da reversão está em trânsito
      expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_fix2_${b.k}`)).result).toBe("applied");
      expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "pending" });
      release(); // o Asaas aplica o valor ANTIGO depois do pagamento
      expect(await revert).toMatchObject({ status: "reverting", sync: "pending" }); // resultado da reversão: lost
    } finally {
      globalThis.fetch = orig;
    }
    expect(asaas.subs.get(b.subId)!.value).toBe(59.9); // divergência externa: Asaas com o valor antigo
    expect(charge(`pay_${b.k}_2`).value).toBe(59.9);
    expect(await sub(b.biz)).toMatchObject({ plan: "essencial", pending_plan: null });

    expect(await s.sync(res.changeId)).toEqual({ sync: "in_progress" }); // espera o prazo da reserva antiga
    await sql("update subscription_plan_changes set sync_locked_until = now() - interval '1 second' where id = $1", [res.changeId]);
    expect(await s.sync(res.changeId)).toEqual({ sync: "done" }); // restaura o valor do plano aplicado
    expect(asaas.subs.get(b.subId)!.value).toBe(29.9);
    expect([2, 3].map((i) => charge(`pay_${b.k}_${i}`).value)).toEqual([29.9, 29.9]);
    expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "done" });
    expect(await s.sync(res.changeId)).toEqual({ sync: "nothing" }); // repetição: nada a fazer
    expect((await ops(res.changeId)).map((o) => `${o.kind}:${o.outcome}`)).toEqual(["apply:done", "apply:done"]);
  });

  it("correção: cobrança futura paga com o novo valor durante a reversão impede a confirmação; pagamento aplicado com franquia", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    const orig = globalThis.fetch;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === ASAAS_ORIGIN && init?.method === "PUT") charge(`pay_${b.k}_1`).status = "RECEIVED"; // cliente paga antes do PUT
      return orig(input, init);
    }) as typeof fetch;
    try {
      expect(await s.revert(b.biz, res.changeId)).toMatchObject({ status: "reverting", sync: "pending" });
    } finally {
      globalThis.fetch = orig;
    }
    expect(charge(`pay_${b.k}_1`).value).toBe(29.9); // paga com o novo valor, não alterada
    expect((await ops(res.changeId)).at(-1)).toMatchObject({ kind: "revert", outcome: "mismatch" });
    expect((await sub(b.biz)).pending_plan).toBe("essencial");
    expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_fix3_${b.k}`)).result).toBe("applied");
    expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "pending" });
  });

  it("guard da reversão: cobrança do ciclo vigente paga com o novo valor impede a confirmação", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    const orig = globalThis.fetch;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === ASAAS_ORIGIN && init?.method === "PUT") {
        const c = charge(`pay_${b.k}_0`); // ciclo vigente (vencimento = início do período)
        c.value = 29.9;
        c.status = "RECEIVED";
      }
      return orig(input, init);
    }) as typeof fetch;
    try {
      expect(await s.revert(b.biz, res.changeId)).toMatchObject({ status: "reverting", sync: "pending" });
    } finally {
      globalThis.fetch = orig;
    }
    expect((await ops(res.changeId)).at(-1)).toMatchObject({ kind: "revert", outcome: "mismatch" });
    expect((await sub(b.biz)).pending_plan).toBe("essencial");
  });

  it("guard da reversão: cobrança vencida (atualizada para o novo valor) paga durante a reversão impede a confirmação", async () => {
    const b = await activeBusiness("profissional");
    charge(`pay_${b.k}_0`).status = "OVERDUE"; // ciclo vigente ainda não pago: o PUT da troca atualiza para o novo valor
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    expect(charge(`pay_${b.k}_0`).value).toBe(29.9);
    const orig = globalThis.fetch;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === ASAAS_ORIGIN && init?.method === "PUT") charge(`pay_${b.k}_0`).status = "RECEIVED"; // paga antes do PUT
      return orig(input, init);
    }) as typeof fetch;
    try {
      expect(await s.revert(b.biz, res.changeId)).toMatchObject({ status: "reverting", sync: "pending" });
    } finally {
      globalThis.fetch = orig;
    }
    expect(charge(`pay_${b.k}_0`).value).toBe(29.9);
    expect((await ops(res.changeId)).at(-1)).toMatchObject({ kind: "revert", outcome: "mismatch" });
    expect((await sub(b.biz)).pending_plan).toBe("essencial");
  });

  it("guard da reversão: pagamento histórico (ciclo anterior) com o novo valor não bloqueia; reversão confirmada", async () => {
    const b = await activeBusiness("profissional");
    // cliente já esteve no Essencial: cobrança de dois ciclos atrás paga com 29,90
    asaas.charges.push({ id: `pay_${b.k}_hist`, subscription: b.subId, customer: b.cus, value: 29.9, dueDate: spDate(-10, -2), status: "RECEIVED" });
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    expect(await s.revert(b.biz, res.changeId)).toMatchObject({ status: "reverting", sync: "done" });
    expect((await change(res.changeId)).status).toBe("reverted");
    expect((await sub(b.biz)).pending_plan).toBeNull();
    expect(charge(`pay_${b.k}_hist`).value).toBe(29.9); // histórico pago não é alterado
  });

  it("quarentena: aplicado após reversão incerta só ressincroniza 1 hora depois, sem efeito financeiro", async () => {
    const b = await activeBusiness("profissional");
    const s = await svc();
    const res = await s.request(b.biz, "essencial");
    if (res.status !== "scheduled") throw new Error("pedido não criado");
    asaas.putFault = "fail";
    expect(await s.revert(b.biz, res.changeId)).toMatchObject({ status: "reverting", sync: "pending" }); // revert/uncertain
    expect((await pay(b, `pay_${b.k}_1`, `evt_c4b_q_${b.k}`)).result).toBe("applied");
    const puts = asaas.puts.length;
    expect(await s.sync(res.changeId)).toEqual({ sync: "quarantine" });
    expect(asaas.puts.length).toBe(puts);
    expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "pending" });
    await sql("update subscription_plan_change_ops set created_at = now() - interval '61 minutes' where change_id = $1 and kind = 'revert'", [res.changeId]);
    expect(await s.sync(res.changeId)).toEqual({ sync: "done" });
    expect(await change(res.changeId)).toMatchObject({ status: "applied", sync_state: "done" });
  });

  it("cartão bloqueado enquanto a tokenização não for validada: nenhum pedido, nenhum PUT", async () => {
    const b = await activeBusiness("essencial", { billingType: "CREDIT_CARD" });
    const puts = asaas.puts.length;
    expect(await (await svc()).request(b.biz, "profissional", true)).toEqual({ status: "refused", reason: "card_not_supported" });
    expect(asaas.puts.length).toBe(puts);
    const [cnt] = await sql<{ n: number }>("select count(*)::int as n from subscription_plan_changes where business_id = $1", [b.biz]);
    expect(cnt!.n).toBe(0);
  });

  it("assinatura não ativa e com cancelamento pedido não trocam de plano", async () => {
    const pastDue = await activeBusiness("essencial");
    await sql("update subscriptions set status = 'past_due' where business_id = $1", [pastDue.biz]);
    expect(await (await svc()).request(pastDue.biz, "profissional", true)).toEqual({ status: "refused", reason: "not_active" });
    const canceling = await activeBusiness("essencial");
    await sql("update subscriptions set cancel_requested_at = now() where business_id = $1", [canceling.biz]);
    expect(await (await svc()).request(canceling.biz, "profissional", true)).toEqual({ status: "refused", reason: "cancel_requested" });
  });
});
