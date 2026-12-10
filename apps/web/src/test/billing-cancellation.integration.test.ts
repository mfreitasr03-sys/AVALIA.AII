// Cancelamento local da assinatura (C4b-2, E7) de ponta a ponta: serviço TS → funções SQL,
// webhook PAYMENT_RESTORED → apply_payment_event (X3c), resolveCycle com fallback por
// nextDueDate (A-5) e finalização pelo ciclo de vida.
// Postgres local com as migrações; API REST do Supabase imitada por fake-postgrest; Asaas simulado.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { NextRequest } from "next/server";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL ?? "";
const SUPABASE_URL = "http://supabase.test";
const ASAAS_ORIGIN = "https://api-sandbox.asaas.com";
const TOKEN = "token-do-webhook-asaas-com-mais-de-32-caracteres";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  ASAAS_API_KEY: "chave-sandbox-de-teste",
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
  calls: [] as string[],
};

function asaasHandler(url: URL, init?: RequestInit): Response {
  const path = url.pathname.replace(/^\/v3/, "");
  const method = init?.method ?? "GET";
  asaas.calls.push(`${method} ${path}`);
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

let n = 0;
/** Negócio ativo no plano dado, com assinatura vinculada e cobranças geradas no Asaas simulado. */
async function activeBusiness(plan: "essencial" | "profissional") {
  const k = ++n;
  const owner = `00000000-0000-0000-0000-0000c4b2${String(k).padStart(4, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão C4b2 ${k}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  const biz = b!.id;
  const subId = `sub_c4b2_${k}`;
  const cus = `cus_c4b2_${k}`;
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
  asaas.subs.set(subId, { id: subId, customer: cus, value, billingType: "PIX", nextDueDate: D1 });
  for (const c of [
    { id: `pay_${k}_0`, dueDate: D0, status: "RECEIVED" as const },
    { id: `pay_${k}_1`, dueDate: D1, status: "PENDING" as const },
    { id: `pay_${k}_2`, dueDate: D2, status: "PENDING" as const },
  ]) {
    asaas.charges.push({ id: c.id, subscription: subId, customer: cus, value, dueDate: c.dueDate, status: c.status });
  }
  return { biz, subId, cus, k };
}
async function trialingBusiness() {
  const k = ++n;
  const owner = `00000000-0000-0000-0000-0000c4b2${String(k).padStart(4, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão C4b2 ${k}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  return { biz: b!.id, k };
}
async function sub(biz: string) {
  const [s] = await sql<{ status: string; plan: string; cancel_requested_at: Date | null; cancel_at: string | null; cancel_provider_confirmed_at: Date | null }>(
    // cancel_at é date: o pg devolve Date; ::text mantém o "YYYY-MM-DD" comparável com D1/D2.
    "select status, plan, cancel_requested_at, cancel_at::text as cancel_at, cancel_provider_confirmed_at from subscriptions where business_id = $1", [biz]);
  return s!;
}
async function ops(biz: string) {
  return sql<{ kind: string; outcome: string }>("select kind, outcome from subscription_cancellation_ops where business_id = $1 order by id", [biz]);
}
async function paymentRow(paymentId: string) {
  const [p] = await sql<{ status: string }>("select status from payments where provider_payment_id = $1", [paymentId]);
  return p;
}
async function svc() {
  const m = await import("@/lib/billing/cancel-subscription");
  const { runSubscriptionLifecycle } = await import("@/lib/billing/subscription-lifecycle");
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const admin = createAdminClient();
  return {
    request: (biz: string) => m.requestCancellation(admin, { businessId: biz }),
    revert: (biz: string) => m.revertCancellation(admin, { businessId: biz }),
    lifecycle: () => runSubscriptionLifecycle(admin),
  };
}
/** Corpo do webhook com os dados pessoais que o Asaas traz (que não podem ser persistidos). */
function asaasBody(id: string, event: string, payment: Record<string, unknown>) {
  return {
    id,
    event,
    dateCreated: "2026-12-05 10:15:00",
    payment: {
      object: "payment",
      customer: "cus_c4b2_1",
      value: 29.9,
      billingType: "PIX",
      status: "RECEIVED",
      ...payment,
    },
  };
}
async function webhook(body: unknown) {
  const { POST } = await import("@/app/api/webhooks/asaas/route");
  const res = await POST(
    new NextRequest("https://app.avalia.test/api/webhooks/asaas", {
      method: "POST",
      headers: { "content-type": "application/json", "asaas-access-token": TOKEN },
      body: JSON.stringify(body),
    }),
  );
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("cancelamento local da assinatura (C4b-2)", () => {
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
  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("pedido: cancel_at = fim do ciclo pago; nada enviado ao Asaas; op registrada", async () => {
    const b = await activeBusiness("essencial");
    const calls = asaas.calls.length;
    const s = await svc();
    expect(await s.request(b.biz)).toEqual({ status: "requested", cancelAt: D1 });
    expect(asaas.calls.length).toBe(calls); // C4b-2 não chama o provedor (a efetivação é a E8)
    expect(await sub(b.biz)).toMatchObject({ status: "active", cancel_at: D1 });
    expect((await sub(b.biz)).cancel_requested_at).not.toBeNull();
    expect(await ops(b.biz)).toEqual([{ kind: "request", outcome: "ok" }]);
  });

  it("pedido repetido → duplicate, mesmo cancel_at, sem nova op; reversão limpa o pedido", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested", cancelAt: D1 });
    expect(await s.request(b.biz)).toEqual({ status: "duplicate", cancelAt: D1 });
    expect((await ops(b.biz)).length).toBe(1);
    expect(await s.revert(b.biz)).toEqual({ status: "reverted" });
    expect(await sub(b.biz)).toMatchObject({ cancel_requested_at: null, cancel_at: null });
    expect(await s.revert(b.biz)).toEqual({ status: "refused", reason: "not_requested" });
  });

  it("trialing → refused not_active; nada gravado", async () => {
    const b = await trialingBusiness();
    const s = await svc();
    expect(await s.request(b.biz)).toEqual({ status: "refused", reason: "not_active" });
    expect(await ops(b.biz)).toEqual([]);
  });

  it("PAYMENT_RESTORED de ponta a ponta (X3c): removida → restaurada → paga, com cota", async () => {
    const b = await activeBusiness("essencial");
    const chargeId = `pay_${b.k}_1`; // ciclo seguinte (vencimento futuro)
    const body = (eventId: string, event: string) =>
      asaasBody(eventId, event, { id: chargeId, customer: b.cus, subscription: b.subId, dueDate: D1, originalDueDate: D1 });
    expect((await webhook(body(`evt_c4b2_${b.k}_del`, "PAYMENT_DELETED"))).body).toMatchObject({ processed: true, result: "applied" });
    expect((await paymentRow(chargeId))?.status).toBe("canceled");
    expect((await webhook(body(`evt_c4b2_${b.k}_res`, "PAYMENT_RESTORED"))).body).toMatchObject({ processed: true, result: "applied" });
    expect((await paymentRow(chargeId))?.status).toBe("pending");
    expect((await webhook(body(`evt_c4b2_${b.k}_recv`, "PAYMENT_RECEIVED"))).body).toMatchObject({ processed: true, result: "applied" });
    expect((await paymentRow(chargeId))?.status).toBe("paid");
    const [g] = await sql<{ quantity: number }>(
      "select g.quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1",
      [chargeId],
    );
    expect(g!.quantity).toBe(20);
  });

  it("A-5: próxima cobrança ainda não gerada — o ciclo é confirmado pelo nextDueDate da assinatura", async () => {
    const b = await activeBusiness("essencial");
    // Simula D6: a próxima cobrança ainda não foi gerada — a listagem só traz a do ciclo vigente.
    asaas.charges = asaas.charges.filter((c) => !(c.subscription === b.subId && c.dueDate > D0));
    asaas.subs.get(b.subId)!.nextDueDate = D1;
    const calls = asaas.calls.length;
    const res = await webhook(
      asaasBody(`evt_c4b2_${b.k}_recv`, "PAYMENT_RECEIVED", { id: `pay_${b.k}_0`, customer: b.cus, subscription: b.subId, dueDate: D0, originalDueDate: D0 }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(asaas.calls.slice(calls)).toContain(`GET /subscriptions/${b.subId}`);
    const [g] = await sql<{ quantity: number }>(
      "select g.quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1",
      [`pay_${b.k}_0`],
    );
    expect(g!.quantity).toBe(20);
  });

  it("A-5 negativo: nextDueDate não posterior ao vencimento — o evento fica pendente, sem ciclo inventado", async () => {
    const b = await activeBusiness("essencial");
    asaas.charges = asaas.charges.filter((c) => !(c.subscription === b.subId && c.dueDate > D0));
    // A próxima cobrança É a que está sendo paga; nada depois dela.
    asaas.subs.get(b.subId)!.nextDueDate = D0;
    const res = await webhook(
      asaasBody(`evt_c4b2_${b.k}_recv`, "PAYMENT_RECEIVED", { id: `pay_${b.k}_0`, customer: b.cus, subscription: b.subId, dueDate: D0, originalDueDate: D0 }),
    );
    expect(res.body).toMatchObject({ received: true, processed: false, result: null });
    expect(await paymentRow(`pay_${b.k}_0`)).toBeUndefined();
  });

  it("A-1 (auditoria E7): cobrança seguinte removida com posterior já gerada — o ciclo é confirmado pelo nextDueDate, não pelo ciclo de 2 meses", async () => {
    const b = await activeBusiness("essencial");
    // Simula D1: a cobrança seguinte (D1) foi removida e a posterior (D2) já existe — a
    // listagem só traz a posterior. Sem a correção, o ciclo calculado teria 2 meses
    // (rejected_period); com ela, o fallback confirma o fim pelo nextDueDate (D1), que a
    // remoção não move (E6 T2).
    asaas.charges = asaas.charges.filter((c) => !(c.subscription === b.subId && c.id === `pay_${b.k}_1`));
    asaas.subs.get(b.subId)!.nextDueDate = D1;
    const calls = asaas.calls.length;
    const res = await webhook(
      asaasBody(`evt_c4b2_${b.k}_recv`, "PAYMENT_RECEIVED", { id: `pay_${b.k}_0`, customer: b.cus, subscription: b.subId, dueDate: D0, originalDueDate: D0 }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(asaas.calls.slice(calls)).toContain(`GET /subscriptions/${b.subId}`); // o fallback consultou a assinatura
    const [g] = await sql<{ quantity: number; valid_from: Date; expires_at: Date }>(
      `select g.quantity, g.valid_from, g.expires_at from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1`,
      [`pay_${b.k}_0`],
    );
    expect(g!.quantity).toBe(20);
    expect(await sql("select (($1::date)::timestamp at time zone 'America/Sao_Paulo') = $2::timestamptz as ok", [D0, g!.valid_from])).toEqual([{ ok: true }]);
    expect(await sql("select (($1::date)::timestamp at time zone 'America/Sao_Paulo') = $2::timestamptz as ok", [D1, g!.expires_at])).toEqual([{ ok: true }]);
  });

  it("finalização pelo lifecycle: só finaliza com o provedor confirmado e a data alcançada", async () => {
    const ok = await activeBusiness("essencial");
    const waiting = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(ok.biz)).toMatchObject({ status: "requested" });
    expect(await s.request(waiting.biz)).toMatchObject({ status: "requested" });
    // Simula a E8 (efetivação no provedor) e a chegada da data só no primeiro negócio
    await sql("update subscriptions set cancel_provider_confirmed_at = now(), cancel_at = current_date - 1 where business_id = $1", [ok.biz]);
    const summary = await s.lifecycle();
    expect(summary.cancelFinalized).toBe(1);
    expect((await sub(ok.biz)).status).toBe("canceled");
    expect((await sub(waiting.biz)).status).toBe("active");
    expect((await sql<{ n: number }>("select count(*)::int as n from billing_subscriptions where business_id = $1 and status = 'ended'", [ok.biz]))[0]!.n).toBe(1);
    expect(await ops(ok.biz)).toEqual([
      { kind: "request", outcome: "ok" },
      { kind: "finalize", outcome: "ok" },
    ]);
  });
});
