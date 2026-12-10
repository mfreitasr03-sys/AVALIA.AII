// Telas de planos e cobrança (E9) de ponta a ponta: resumo da cobrança (getBillingSummary),
// descarte do checkout em voo (abandonPendingCheckout) e guarda da reversão durante a
// efetivação (M-1 da E8) — serviço TS → funções SQL.
// Postgres local com as migrações; API REST do Supabase imitada por fake-postgrest.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL ?? "";
const SUPABASE_URL = "http://supabase.test";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
});

let pool: Pool;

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
const D0 = spDate(-10); // início do ciclo vigente
const D1 = spDate(-10, 1); // fim do ciclo vigente

let n = 0;
async function newBusiness() {
  const k = ++n;
  const owner = `00000000-0000-0000-0000-0000e9${String(k).padStart(6, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão E9 ${k}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  return { biz: b!.id, k };
}
/** Negócio ativo no plano dado, com assinatura vinculada. */
async function activeBusiness(plan: "essencial" | "profissional" = "essencial") {
  const { biz, k } = await newBusiness();
  const subId = `sub_e9_${k}`;
  const cus = `cus_e9_${k}`;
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
  return { biz, subId, cus, k };
}
/** Estado M1 da E5.1: assinatura reativada pelo pagamento tardio com o checkout em voo. */
async function m1Business() {
  const { biz, k } = await newBusiness();
  const oldSub = `sub_e9_${k}_OLD`;
  const cus = `cus_e9_${k}`;
  await sql(
    `insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, provider_subscription_id, status, linked_at, ended_at)
     values ($1, 'asaas', 'essencial', $2, $3, 'ended', now(), now())`,
    [biz, cus, oldSub],
  );
  await sql(
    `insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, status, checkout_locked_until)
     values ($1, 'asaas', 'essencial', $2, 'pending', now() - interval '1 second')`,
    [biz, cus],
  );
  await sql(
    `update subscriptions set status = 'active', plan = 'essencial', billing_provider = 'asaas',
            provider_customer_id = $2, provider_subscription_id = $3, pending_plan = 'essencial',
            current_period_start = sp_midnight($4::date), current_period_end = sp_midnight($5::date)
      where business_id = $1`,
    [biz, cus, oldSub, D0, D1],
  );
  return { biz, k };
}
async function grantCredits(biz: string, quantity: number) {
  const [p] = await sql<{ id: string }>(
    `insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, period_start, period_end, paid_at)
     values ($1, 'asaas', $2, 'subscription', 'essencial', 2990, 'paid', sp_midnight($3::date), sp_midnight($4::date), now())
     returning id`,
    [biz, `pay_e9_${biz.slice(-4)}`, D0, D1],
  );
  await sql(
    `insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
     values ($1, 'plan_cycle', 'essencial', $2, $3, sp_midnight($4::date), sp_midnight($4::date), sp_midnight($5::date))`,
    [biz, p!.id, quantity, D0, D1],
  );
}
async function svc() {
  const summary = await import("@/lib/billing/plan-summary");
  const abandon = await import("@/lib/billing/abandon-checkout");
  const cancel = await import("@/lib/billing/cancel-subscription");
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const admin = createAdminClient();
  return {
    getSummary: (biz: string) => summary.getBillingSummary(admin, biz),
    abandon: (biz: string) => abandon.abandonPendingCheckout(admin, { businessId: biz }),
    requestCancel: (biz: string) => cancel.requestCancellation(admin, { businessId: biz }),
    revertCancel: (biz: string) => cancel.revertCancellation(admin, { businessId: biz }),
  };
}

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("telas de planos e cobrança (E9)", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) return fakeSupabase(input, init);
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;
  });
  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("resumo: assinatura ativa com créditos e última cobrança", async () => {
    const b = await activeBusiness("essencial");
    await grantCredits(b.biz, 20);
    const s = await svc();
    const summary = await s.getSummary(b.biz);
    expect(summary.subscription?.status).toBe("active");
    expect(summary.subscription?.plan).toBe("essencial");
    expect(summary.credits).toBe(20);
    expect(summary.pendingCheckout).toBeNull();
    expect(summary.openPlanChange).toBeNull();
    expect(summary.recentPayments).toHaveLength(1);
    expect(summary.recentPayments[0]).toMatchObject({ kind: "subscription", status: "paid", amount_cents: 2990 });
  });

  it("resumo: em teste, sem plano; 10 créditos do trial", async () => {
    const { biz } = await newBusiness();
    const s = await svc();
    const summary = await s.getSummary(biz);
    expect(summary.subscription?.status).toBe("trialing");
    expect(summary.subscription?.plan).toBeNull();
    expect(summary.credits).toBe(10); // o trial concede 10 mensagens na criação
    expect(summary.pendingCheckout).toBeNull();
    expect(summary.recentPayments).toEqual([]);
  });

  it("M1: resumo expõe o checkout em voo; o descarte o encerra e libera o resumo", async () => {
    const b = await m1Business();
    const s = await svc();
    const before = await s.getSummary(b.biz);
    expect(before.subscription?.status).toBe("active");
    expect(before.pendingCheckout).toMatchObject({ plan: "essencial" });
    expect(await s.abandon(b.biz)).toEqual({ status: "abandoned" });
    const after = await s.getSummary(b.biz);
    expect(after.pendingCheckout).toBeNull();
    expect(after.subscription?.status).toBe("active");
    // A linha antiga segue encerrada: o vínculo só volta no próximo pagamento mensal.
    const [rows] = await sql<{ n: number }>(
      "select count(*)::int as n from billing_subscriptions where business_id = $1 and status = 'ended'", [b.biz]);
    expect(rows!.n).toBe(2);
  });

  it("M1: descarte com reserva vigente é recusado (in_progress)", async () => {
    const { biz } = await newBusiness();
    await sql(
      `insert into billing_subscriptions (business_id, provider, plan, provider_customer_id, status, checkout_locked_until)
       values ($1, 'asaas', 'essencial', 'cus_e9_x', 'pending', now() + interval '60 seconds')`,
      [biz],
    );
    const s = await svc();
    expect(await s.abandon(biz)).toEqual({ status: "refused", reason: "in_progress" });
    expect((await s.getSummary(biz)).pendingCheckout).not.toBeNull();
  });

  it("M-1 (E8): reversão recusada com a trava de efetivação vigente; liberada após vencer", async () => {
    const b = await activeBusiness("essencial");
    const s = await svc();
    expect(await s.requestCancel(b.biz)).toMatchObject({ status: "requested", cancelAt: D1 });
    const [claim] = await sql<{ status: string; direction: string; token: string }>(
      "select * from claim_cancel_effectuation($1)", [b.biz]);
    expect(claim!.status).toBe("ok");
    expect(claim!.direction).toBe("effectuate");
    expect(await s.revertCancel(b.biz)).toEqual({ status: "refused", reason: "effectuation_in_progress" });
    await sql("update subscriptions set cancel_effectuate_locked_until = now() - interval '1 second' where business_id = $1", [b.biz]);
    expect(await s.revertCancel(b.biz)).toEqual({ status: "reverted" });
  });
});
