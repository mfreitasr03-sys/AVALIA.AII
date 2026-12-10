// Eventos tardios de assinaturas anteriores (C4f): rota → webhook_events → fila → apply_payment_event.
// O negócio trocou de assinatura (sub_L_OLD encerrada no histórico, sub_L_NEW vigente): eventos da
// antiga deixam de ficar "unlinked" até esgotar — são roteados pelo histórico (billing_subscriptions)
// e o banco aplica só os efeitos permitidos sobre o pagamento dela, sem tocar a vigente.
// Postgres local com as migrações; API REST do Supabase imitada por fake-postgrest; Asaas simulado.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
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
  ASAAS_API_KEY: "chave-de-teste",
  ASAAS_BASE_URL: `${ASAAS_ORIGIN}/v3`,
  ASAAS_WEBHOOK_TOKEN: TOKEN,
});

const OWNER = "00000000-0000-0000-0000-00000000e5f1";
let pool: Pool;
let businessId = "";
/** Cobranças já geradas por assinatura, como o Asaas devolveria em GET /subscriptions/{id}/payments. */
const asaasCharges: Record<string, { id: string; dueDate: string }[]> = {};
const asaasCalls: string[] = [];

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
// Ciclos: assinatura anterior em [-70d, -40d) e [-40d, -10d); vigente em [-10d, +1 mês)
const OLD1 = spDate(-70);
const OLD2 = spDate(-70, 1);
const CUR1 = spDate(-10);
const CUR2 = spDate(-10, 1);

/** Corpo do Asaas (com os dados pessoais que ele traz e que não podem ser persistidos). */
function asaasBody(id: string, event: string, payment: Record<string, unknown>) {
  return {
    id,
    event,
    dateCreated: "2026-12-05 10:15:00",
    account: { id: "acc_1", ownerId: "own_1" },
    payment: {
      object: "payment",
      customer: "cus_L1",
      value: 29.9,
      netValue: 28.41,
      billingType: "PIX",
      status: "RECEIVED",
      description: "Salão da Lia — Essencial",
      customerName: "Lia Souza",
      email: "lia@salao.test",
      cpfCnpj: "12345678909",
      ...payment,
    },
  };
}

async function webhook(body: unknown) {
  const { POST } = await import("@/app/api/webhooks/asaas/route");
  const res = await POST(
    new NextRequest("https://app.avalia.test/api/webhooks/asaas", {
      method: "POST",
      body: JSON.stringify(body),
      headers: { "content-type": "application/json", "asaas-access-token": TOKEN },
    }),
  );
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}

async function eventRow(externalId: string) {
  const [row] = await sql<{ processed_at: Date | null; result: string | null; error: string | null }>(
    "select processed_at, result, error from webhook_events where provider = 'asaas' and external_id = $1",
    [externalId],
  );
  return row;
}
async function count(text: string, values: unknown[] = []) {
  const [row] = await sql<{ n: number }>(`select count(*)::int as n from (${text}) q`, values);
  return row!.n;
}
async function subscriptionRow() {
  const [row] = await sql<{ status: string; plan: string; provider_subscription_id: string; grace_until: Date | null }>(
    "select status, plan, provider_subscription_id, grace_until from subscriptions where business_id = $1",
    [businessId],
  );
  return row!;
}

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("eventos tardios de assinatura anterior (C4f)", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) return fakeSupabase(input, init);
      if (url.origin === ASAAS_ORIGIN) {
        asaasCalls.push(url.pathname);
        const match = url.pathname.match(/^\/v3\/subscriptions\/([^/]+)\/payments$/);
        if (!match) return new Response("Not found", { status: 404 });
        const charges = (asaasCharges[match[1]!] ?? []).map((c) => ({
          object: "payment",
          id: c.id,
          customer: "cus_L1",
          subscription: match[1],
          status: "PENDING",
          value: 59.9,
          dueDate: c.dueDate,
          billingType: "PIX",
          deleted: false,
        }));
        return Response.json({ object: "list", hasMore: false, totalCount: charges.length, limit: 100, offset: 0, data: charges });
      }
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;

    await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [OWNER, JSON.stringify({ business_name: "Salão Tardio" })]);
    const [business] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [OWNER]);
    businessId = business!.id;

    // Vigente: profissional (sub_L_NEW), ciclo atual já em curso.
    await sql(
      `update subscriptions set status = 'active', plan = 'profissional', billing_provider = 'asaas',
              provider_customer_id = 'cus_L1', provider_subscription_id = 'sub_L_NEW', grace_until = null,
              current_period_start = ($1::date)::timestamp at time zone 'America/Sao_Paulo',
              current_period_end = ($2::date)::timestamp at time zone 'America/Sao_Paulo'
        where business_id = $3`,
      [CUR1, CUR2, businessId],
    );
    // Histórico: a anterior (essencial, encerrada) e a vigente (ativa).
    await sql(
      `insert into billing_subscriptions (business_id, provider, plan, status, provider_customer_id, provider_subscription_id, linked_at, ended_at)
       values ($1, 'asaas', 'essencial', 'ended', 'cus_L1', 'sub_L_OLD', now() - interval '70 days', now() - interval '10 days'),
              ($1, 'asaas', 'profissional', 'active', 'cus_L1', 'sub_L_NEW', now() - interval '10 days', null)`,
      [businessId],
    );
    // Pagamentos da assinatura anterior: um pago com cota do ciclo; um pendente do ciclo seguinte.
    await sql(
      `insert into payments (business_id, provider, provider_payment_id, kind, plan, amount_cents, status, paid_at, period_start, period_end)
       values ($1, 'asaas', 'pay_L_PAID', 'subscription', 'essencial', 2990, 'paid',
               ($2::date)::timestamp at time zone 'America/Sao_Paulo',
               ($2::date)::timestamp at time zone 'America/Sao_Paulo',
               ($3::date)::timestamp at time zone 'America/Sao_Paulo'),
              ($1, 'asaas', 'pay_L_PEND', 'subscription', 'essencial', 2990, 'pending', null,
               ($3::date)::timestamp at time zone 'America/Sao_Paulo',
               ($4::date)::timestamp at time zone 'America/Sao_Paulo')`,
      [businessId, OLD1, OLD2, CUR1],
    );
    await sql(
      `insert into credit_grants (business_id, source, plan, payment_id, quantity, period_start, valid_from, expires_at)
       select $1, 'plan_cycle', 'essencial', id, 20,
              ($2::date)::timestamp at time zone 'America/Sao_Paulo',
              ($2::date)::timestamp at time zone 'America/Sao_Paulo',
              ($3::date)::timestamp at time zone 'America/Sao_Paulo'
         from payments where provider_payment_id = 'pay_L_PAID'`,
      [businessId, OLD1, OLD2],
    );
    // Só a vigente tem cobranças listáveis no Asaas simulado; a anterior nem é consultada.
    asaasCharges.sub_L_NEW = [
      { id: "pay_L_NEW1", dueDate: CUR1 },
      { id: "pay_L_NEW2", dueDate: CUR2 },
    ];
  });

  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("estorno tardio: aplicado ao pagamento da assinatura anterior, revoga a cota e não toca a vigente", async () => {
    const res = await webhook(asaasBody("evt_L_refund", "PAYMENT_REFUNDED", { id: "pay_L_PAID", subscription: "sub_L_OLD", dueDate: OLD1 }));
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(await sql("select status from payments where provider_payment_id = 'pay_L_PAID'")).toEqual([{ status: "refunded" }]);
    const [grant] = await sql<{ remaining: number }>(
      "select g.remaining from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_L_PAID'",
    );
    expect(grant!.remaining).toBe(0);
    expect(await subscriptionRow()).toMatchObject({ status: "active", plan: "profissional", provider_subscription_id: "sub_L_NEW", grace_until: null });
  });

  it("pagamento desconhecido da assinatura anterior: conciliação, sem registrar, sem conceder e sem consultar o Asaas", async () => {
    const res = await webhook(asaasBody("evt_L_late", "PAYMENT_RECEIVED", { id: "pay_L_LATE", subscription: "sub_L_OLD", dueDate: OLD2, originalDueDate: OLD2 }));
    expect(res.body).toMatchObject({ processed: true, result: "reconcile_historical_payment" });
    expect(await count("select 1 from payments where provider_payment_id = 'pay_L_LATE'")).toBe(0);
    expect(await count("select 1 from billing_events_attention where external_id = 'evt_L_late' and attention = 'reconciliation'")).toBe(1);
    expect(asaasCalls.filter((c) => c.includes("sub_L_OLD"))).toEqual([]);
    expect(await subscriptionRow()).toMatchObject({ status: "active", provider_subscription_id: "sub_L_NEW" });
  });

  it("vencimento tardio: registrado no pagamento existente, sem past_due nem grace na vigente", async () => {
    const res = await webhook(asaasBody("evt_L_overdue", "PAYMENT_OVERDUE", { id: "pay_L_PEND", subscription: "sub_L_OLD", dueDate: OLD2 }));
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(await sql("select status from payments where provider_payment_id = 'pay_L_PEND'")).toEqual([{ status: "overdue" }]);
    expect(await subscriptionRow()).toMatchObject({ status: "active", plan: "profissional", provider_subscription_id: "sub_L_NEW", grace_until: null });
  });

  it("regressão: evento da vigente continua aplicado com cota do ciclo", async () => {
    const res = await webhook(
      asaasBody("evt_L_new", "PAYMENT_RECEIVED", { id: "pay_L_NEW1", subscription: "sub_L_NEW", value: 59.9, dueDate: CUR1, originalDueDate: CUR1 }),
    );
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(asaasCalls).toContain("/v3/subscriptions/sub_L_NEW/payments");
    const [grant] = await sql<{ quantity: number }>(
      "select g.quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_L_NEW1'",
    );
    expect(grant!.quantity).toBe(50);
  });

  it("assinatura sem nenhum histórico: continua pendente (unlinked), como hoje", async () => {
    const res = await webhook(asaasBody("evt_L_ghost", "PAYMENT_RECEIVED", { id: "pay_L_GHOST", subscription: "sub_GHOST", dueDate: CUR1 }));
    expect(res.body).toMatchObject({ processed: false, result: null });
    const row = await eventRow("evt_L_ghost");
    expect(row).toMatchObject({ processed_at: null, result: null });
    expect(row!.error).toMatch(/vínculo/);
    expect(await count("select 1 from payments where provider_payment_id = 'pay_L_GHOST'")).toBe(0);
  });
});
