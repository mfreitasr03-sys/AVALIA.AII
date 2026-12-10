// Efetivação do cancelamento no provedor (C4b-3, E8) de ponta a ponta: job
// /api/jobs/cancel-effectuate → PUT endDate + remoção de futuras + confirmação por leitura,
// caminho DELETE (M-1), provedor sem a assinatura, cleanup da reversão e webhooks SUBSCRIPTION_*.
// Postgres local com as migrações; API REST do Supabase imitada por fake-postgrest; Asaas simulado.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { NextRequest } from "next/server";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL ?? "";
const SUPABASE_URL = "http://supabase.test";
const ASAAS_ORIGIN = "https://api-sandbox.asaas.com";
const TOKEN = "token-do-webhook-asaas-com-mais-de-32-caracteres";
const CRON_SECRET = "segredo-do-cron-de-teste";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  ASAAS_API_KEY: "chave-sandbox-de-teste",
  ASAAS_BASE_URL: `${ASAAS_ORIGIN}/v3`,
  ASAAS_WEBHOOK_TOKEN: TOKEN,
  CRON_SECRET,
});

let pool: Pool;

// ---------------------------------------------------------------- Asaas simulado
type Sub = { id: string; customer: string; value: number; billingType: string; nextDueDate: string; endDate: string | null; deleted: boolean };
type Charge = { id: string; subscription: string; customer: string; value: number; dueDate: string; status: "PENDING" | "RECEIVED" | "CONFIRMED" | "OVERDUE"; deleted: boolean };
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
    billingType: s.billingType, nextDueDate: s.nextDueDate, endDate: s.endDate, deleted: s.deleted });
  const chargeDto = (c: Charge) => ({ object: "payment", id: c.id, customer: c.customer, subscription: c.subscription, status: c.status, value: c.value,
    dueDate: c.dueDate, billingType: "PIX", invoiceUrl: `https://sandbox.asaas.com/i/${c.id}`, deleted: c.deleted });
  const payments = path.match(/^\/subscriptions\/([^/]+)\/payments$/);
  if (payments && method === "GET") {
    // A listagem EXCLUI as removidas (D1).
    const data = asaas.charges.filter((c) => c.subscription === payments[1] && !c.deleted).map(chargeDto);
    return Response.json({ object: "list", hasMore: false, totalCount: data.length, limit: 100, offset: 0, data });
  }
  const oneCharge = path.match(/^\/payments\/([^/]+)$/);
  if (oneCharge) {
    const c = asaas.charges.find((x) => x.id === oneCharge[1]);
    if (!c) return new Response("Not found", { status: 404 });
    if (method === "GET") return Response.json(chargeDto(c));
    if (method === "DELETE") {
      // Paga → 400 invalid_action (H6): o Asaas recusa remover cobrança paga.
      if (c.status === "RECEIVED" || c.status === "CONFIRMED") {
        return Response.json({ errors: [{ code: "invalid_action", description: "pagamento já recebido" }] }, { status: 400 });
      }
      c.deleted = true;
      return Response.json({ id: c.id, deleted: true });
    }
    return new Response("Not found", { status: 404 });
  }
  const restore = path.match(/^\/payments\/([^/]+)\/restore$/);
  if (restore && method === "POST") {
    const c = asaas.charges.find((x) => x.id === restore[1]);
    if (!c) return new Response("Not found", { status: 404 });
    c.deleted = false; // D11: o restore preserva o status; D10: não reativa a assinatura.
    return Response.json(chargeDto(c));
  }
  const one = path.match(/^\/subscriptions\/([^/]+)$/);
  if (one) {
    const s = asaas.subs.get(one[1]!);
    if (method === "PUT") {
      if (!s || s.deleted) return new Response("Not found", { status: 404 });
      const body = JSON.parse(String(init?.body ?? "{}")) as { endDate?: string | null };
      if ("endDate" in body) s.endDate = body.endDate ?? null; // null limpa o fim (H3)
      return Response.json(subDto(s));
    }
    if (method === "DELETE") {
      if (!s || s.deleted) return new Response("Not found", { status: 404 });
      s.deleted = true;
      // E6 T9a/T6b: o DELETE remove as pendentes/vencidas e preserva a paga.
      for (const c of asaas.charges.filter((x) => x.subscription === s.id)) {
        if (c.status === "PENDING" || c.status === "OVERDUE") c.deleted = true;
      }
      return Response.json({ id: s.id, deleted: true });
    }
    if (!s || s.deleted) return new Response("Not found", { status: 404 });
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
    const day = d.getUTCDate();
    d.setUTCDate(1);
    d.setUTCMonth(d.getUTCMonth() + months);
    d.setUTCDate(Math.min(day, new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).getUTCDate()));
  }
  return d.toISOString().slice(0, 10);
}
/** Data civil YYYY-MM-DD − 1 dia (endDate = cancel_at − 1). */
function minusDay(date: string): string {
  const d = new Date(`${date}T12:00:00Z`);
  d.setUTCDate(d.getUTCDate() - 1);
  return d.toISOString().slice(0, 10);
}
const D0 = spDate(-10); // início do ciclo vigente
const D1 = spDate(-10, 1); // próxima cobrança (fim do ciclo vigente = cancel_at)
const D2 = spDate(-10, 2);

let n = 0;
/** Negócio ativo no plano dado, com assinatura vinculada e cobranças geradas no Asaas simulado. */
async function activeBusiness(plan: "essencial" | "profissional") {
  const k = ++n;
  const owner = `00000000-0000-0000-0000-0000c4b3${String(k).padStart(4, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão C4b3 ${k}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  const biz = b!.id;
  const subId = `sub_c4b3_${k}`;
  const cus = `cus_c4b3_${k}`;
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
  asaas.subs.set(subId, { id: subId, customer: cus, value, billingType: "PIX", nextDueDate: D1, endDate: null, deleted: false });
  for (const c of [
    { id: `pay_${k}_0`, dueDate: D0, status: "RECEIVED" as const },
    { id: `pay_${k}_1`, dueDate: D1, status: "PENDING" as const },
    { id: `pay_${k}_2`, dueDate: D2, status: "PENDING" as const },
  ]) {
    asaas.charges.push({ id: c.id, subscription: subId, customer: cus, value, dueDate: c.dueDate, status: c.status, deleted: false });
  }
  return { biz, subId, cus, k };
}
async function sub(biz: string) {
  const [s] = await sql<{ status: string; plan: string; cancel_requested_at: Date | null; cancel_at: string | null; cancel_provider_confirmed_at: Date | null }>(
    "select status, plan, cancel_requested_at, cancel_at::text as cancel_at, cancel_provider_confirmed_at from subscriptions where business_id = $1", [biz]);
  return s!;
}
async function ops(biz: string) {
  return sql<{ kind: string; outcome: string; detail: Record<string, unknown> | null }>(
    "select kind, outcome, detail from subscription_cancellation_ops where business_id = $1 order by id", [biz]);
}
/** Envelhece a linha para o job selecionar (idade mínima de 5 min em updated_at). */
async function age(biz: string) {
  await sql("update subscriptions set updated_at = now() - interval '10 minutes' where business_id = $1", [biz]);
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
async function effectuateJob() {
  const { POST } = await import("@/app/api/jobs/cancel-effectuate/route");
  const res = await POST(
    new NextRequest("https://app.avalia.test/api/jobs/cancel-effectuate", {
      method: "POST",
      headers: { authorization: `Bearer ${CRON_SECRET}` },
    }),
  );
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}
/** Corpo do webhook com o objeto subscription do Asaas. */
function subBody(id: string, event: string, subscription: Record<string, unknown>) {
  return {
    id,
    event,
    dateCreated: "2026-12-05 10:15:00",
    subscription: {
      object: "subscription",
      customer: "cus_c4b3_1",
      status: "ACTIVE",
      value: 29.9,
      nextDueDate: D1,
      cycle: "MONTHLY",
      billingType: "PIX",
      deleted: false,
      ...subscription,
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

describeIfDb("efetivação do cancelamento no provedor (C4b-3)", () => {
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

  it("effectuate PUT: endDate = cancel_at − 1, futuras removidas, flag gravado, op com detail; lifecycle finaliza", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested", cancelAt: D1 });
    await age(b.biz);
    const calls = asaas.calls.length;
    const job = await effectuateJob();
    expect(job).toMatchObject({ status: 200, body: { selected: 1, done: 1, pending: 0 } });
    const fresh = asaas.calls.slice(calls);
    expect(fresh).toContain(`PUT /subscriptions/${b.subId}`);
    expect(fresh.filter((c) => c.startsWith("DELETE /payments/"))).toHaveLength(2);
    expect(asaas.subs.get(b.subId)!.endDate).toBe(minusDay(D1));
    expect(asaas.charges.filter((c) => c.subscription === b.subId && c.deleted).map((c) => c.id).sort()).toEqual([
      `pay_${b.k}_1`,
      `pay_${b.k}_2`,
    ]);
    expect(asaas.charges.find((c) => c.id === `pay_${b.k}_0`)!.deleted).toBe(false); // paga fica
    expect((await sub(b.biz)).cancel_provider_confirmed_at).not.toBeNull();
    const [op] = (await ops(b.biz)).slice(-1);
    expect(op!.kind).toBe("effectuate");
    expect(op!.outcome).toBe("done");
    expect((op!.detail as { deleted: { id: string }[] }).deleted.map((d) => d.id).sort()).toEqual([
      `pay_${b.k}_1`,
      `pay_${b.k}_2`,
    ]);
    // Com o cancel_at alcançado, o lifecycle finaliza o pedido.
    await sql("update subscriptions set cancel_at = current_date - 1 where business_id = $1", [b.biz]);
    const summary = await s.lifecycle();
    expect(summary.cancelFinalized).toBe(1);
    expect((await sub(b.biz)).status).toBe("canceled");
  });

  it("PUT pulado quando o endDate já está correto; as futuras ainda são removidas", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested" });
    asaas.subs.get(b.subId)!.endDate = minusDay(D1); // já efetivado por fora (ex.: dashboard)
    await age(b.biz);
    const calls = asaas.calls.length;
    const job = await effectuateJob();
    expect(job.body).toMatchObject({ selected: 1, done: 1 });
    const fresh = asaas.calls.slice(calls);
    expect(fresh.some((c) => c.startsWith("PUT /subscriptions/"))).toBe(false);
    expect(fresh.filter((c) => c.startsWith("DELETE /payments/"))).toHaveLength(2);
    expect((await sub(b.biz)).cancel_provider_confirmed_at).not.toBeNull();
  });

  it("caminho DELETE (M-1): assinatura já cancelada localmente com pedido pendente", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested" });
    // Simula a tolerância: cancelou localmente com o pedido pendente e sem confirmação.
    await sql("update subscriptions set status = 'canceled', canceled_at = now() where business_id = $1", [b.biz]);
    await age(b.biz);
    const calls = asaas.calls.length;
    const job = await effectuateJob();
    expect(job.body).toMatchObject({ selected: 1, done: 1 });
    const fresh = asaas.calls.slice(calls);
    expect(fresh).toContain(`DELETE /subscriptions/${b.subId}`);
    expect(fresh.some((c) => c.startsWith("PUT /subscriptions/"))).toBe(false);
    expect(asaas.subs.get(b.subId)!.deleted).toBe(true);
    // O DELETE removeu as pendentes junto (T9a) e preservou a paga.
    expect(asaas.charges.find((c) => c.id === `pay_${b.k}_1`)!.deleted).toBe(true);
    expect(asaas.charges.find((c) => c.id === `pay_${b.k}_0`)!.deleted).toBe(false);
    expect((await sub(b.biz)).cancel_provider_confirmed_at).not.toBeNull();
    const [op] = (await ops(b.biz)).slice(-1);
    expect(op!.detail).toMatchObject({ method: "delete" });
  });

  it("provedor já sem a assinatura (404) → done, sem PUT nem DELETE", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested" });
    asaas.subs.delete(b.subId);
    await age(b.biz);
    const calls = asaas.calls.length;
    const job = await effectuateJob();
    expect(job.body).toMatchObject({ selected: 1, done: 1 });
    const fresh = asaas.calls.slice(calls);
    expect(fresh.some((c) => c.startsWith("PUT /subscriptions/") || c.startsWith("DELETE /subscriptions/"))).toBe(false);
    expect((await sub(b.biz)).cancel_provider_confirmed_at).not.toBeNull();
    const [op] = (await ops(b.biz)).slice(-1);
    expect(op!.detail).toMatchObject({ provider_deleted: true });
  });

  it("cleanup: reversão limpa o endDate e restaura as removidas; flag limpo", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested" });
    await age(b.biz);
    expect((await effectuateJob()).body).toMatchObject({ done: 1 });
    expect(asaas.subs.get(b.subId)!.endDate).toBe(minusDay(D1));
    expect(await s.revert(b.biz)).toEqual({ status: "reverted" });
    await age(b.biz);
    const calls = asaas.calls.length;
    const job = await effectuateJob();
    expect(job.body).toMatchObject({ selected: 1, done: 1 });
    const fresh = asaas.calls.slice(calls);
    expect(fresh).toContain(`PUT /subscriptions/${b.subId}`);
    expect(fresh.filter((c) => c.startsWith("POST /payments/") && c.endsWith("/restore"))).toHaveLength(2);
    expect(asaas.subs.get(b.subId)!.endDate).toBeNull();
    expect(asaas.charges.filter((c) => c.subscription === b.subId).every((c) => !c.deleted)).toBe(true);
    expect((await sub(b.biz)).cancel_provider_confirmed_at).toBeNull();
    const [op] = (await ops(b.biz)).slice(-1);
    expect(op!.detail).toMatchObject({ direction: "cleanup", end_date_cleared: true });
    expect((op!.detail as { restored: string[] }).restored.sort()).toEqual([`pay_${b.k}_1`, `pay_${b.k}_2`]);
  });

  it("cleanup com provedor removido → mismatch, flag mantido", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested" });
    await age(b.biz);
    expect((await effectuateJob()).body).toMatchObject({ done: 1 });
    expect(await s.revert(b.biz)).toEqual({ status: "reverted" });
    asaas.subs.delete(b.subId);
    await age(b.biz);
    const job = await effectuateJob();
    expect(job.body).toMatchObject({ selected: 1, done: 0, pending: 1 });
    expect((await sub(b.biz)).cancel_provider_confirmed_at).not.toBeNull();
    const [op] = (await ops(b.biz)).slice(-1);
    expect(op!.outcome).toBe("mismatch");
  });

  it("webhook SUBSCRIPTION_UPDATED com fim estranho → reconcile_enddate_mismatch", async () => {
    const b = await activeBusiness("essencial");
    asaas.subs.get(b.subId)!.endDate = D1; // fim no provedor que o local não espera
    const res = await webhook(
      subBody(`evt_c4b3_${b.k}_upd`, "SUBSCRIPTION_UPDATED", { id: b.subId, customer: b.cus }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "reconcile_enddate_mismatch" });
  });

  it("webhook SUBSCRIPTION_UPDATED após a efetivação → applied", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.request(b.biz)).toMatchObject({ status: "requested" });
    await age(b.biz);
    expect((await effectuateJob()).body).toMatchObject({ done: 1 });
    const res = await webhook(
      subBody(`evt_c4b3_${b.k}_upd2`, "SUBSCRIPTION_UPDATED", { id: b.subId, customer: b.cus }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
  });

  it("webhook SUBSCRIPTION_DELETED da vigente ativa → reconcile_provider_deleted", async () => {
    const b = await activeBusiness("essencial");
    const res = await webhook(
      subBody(`evt_c4b3_${b.k}_del`, "SUBSCRIPTION_DELETED", { id: b.subId, customer: b.cus, deleted: true }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "reconcile_provider_deleted" });
  });

  it("webhook SUBSCRIPTION_CREATED vinculada → applied; desconhecida → pendente (unlinked)", async () => {
    const b = await activeBusiness("essencial");
    const res = await webhook(
      subBody(`evt_c4b3_${b.k}_cre`, "SUBSCRIPTION_CREATED", { id: b.subId, customer: b.cus }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    const unknown = await webhook(
      subBody(`evt_c4b3_${b.k}_unk`, "SUBSCRIPTION_UPDATED", { id: "sub_desconhecida", customer: "cus_9" }),
    );
    expect(unknown.body).toMatchObject({ received: true, processed: false, result: null });
  });
});
