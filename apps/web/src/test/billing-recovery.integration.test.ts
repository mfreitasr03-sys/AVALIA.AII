// Recuperação da fila de eventos financeiros (C3d) de ponta a ponta:
// webhook (só o próprio evento) → pendentes → /api/jobs/billing-events → apply_payment_event.
// Postgres local com as migrações; API REST do Supabase imitada por fake-postgrest; Asaas simulado.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { NextRequest } from "next/server";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL;
const SUPABASE_URL = "http://supabase.test";
const ASAAS_ORIGIN = "https://api-sandbox.asaas.com";
const TOKEN = "token-do-webhook-asaas-com-mais-de-32-caracteres";
const CRON = "cron-secret-de-teste-c3d";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  ASAAS_API_KEY: "$aact_hmlg_chave-de-teste",
  ASAAS_BASE_URL: `${ASAAS_ORIGIN}/v3`,
  ASAAS_WEBHOOK_TOKEN: TOKEN,
  CRON_SECRET: CRON,
});

const OWNER = "00000000-0000-0000-0000-00000000c3d1";
let pool: Pool;
let businessId = "";
const faults = { failApply: 0 };
const asaasCharges: Record<string, { id: string; dueDate: string }[]> = {};

async function sql<T extends Record<string, unknown> = Record<string, unknown>>(text: string, values: unknown[] = []) {
  return (await pool.query<T>(text, values)).rows;
}
async function count(text: string, values: unknown[] = []) {
  const [row] = await sql<{ n: number }>(`select count(*)::int as n from (${text}) q`, values);
  return row!.n;
}
async function eventRow(externalId: string) {
  const [row] = await sql<{ id: string; processed_at: Date | null; result: string | null; error: string | null; attempts: number; lock_token: string | null }>(
    "select id::text, processed_at, result, error, attempts, lock_token from webhook_events where provider = 'asaas' and external_id = $1",
    [externalId],
  );
  return row!;
}
const grants = (paymentId: string) =>
  count("select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1", [paymentId]);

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
const D1 = spDate(-2);
const D2 = spDate(-2, 1);

function asaasBody(id: string, event: string, payment: Record<string, unknown>) {
  return {
    id,
    event,
    dateCreated: "2026-12-05 10:15:00",
    payment: { object: "payment", customer: "cus_R1", value: 29.9, billingType: "PIX", status: "RECEIVED", ...payment },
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

async function job(authorization: string | null = `Bearer ${CRON}`) {
  const { POST } = await import("@/app/api/jobs/billing-events/route");
  const headers: Record<string, string> = {};
  if (authorization !== null) headers.authorization = authorization;
  const res = await POST(new NextRequest("https://app.avalia.test/api/jobs/billing-events", { method: "POST", headers }));
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("job de recuperação de eventos financeiros (C3d)", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) {
        if (faults.failApply > 0 && url.pathname.endsWith("/rpc/apply_payment_event")) {
          faults.failApply -= 1;
          return Response.json({ code: "08006", message: "conexão perdida (simulada)" }, { status: 503 });
        }
        return fakeSupabase(input, init);
      }
      if (url.origin === ASAAS_ORIGIN) {
        const match = url.pathname.match(/^\/v3\/subscriptions\/([^/]+)\/payments$/);
        if (!match) return new Response("Not found", { status: 404 });
        const data = (asaasCharges[match[1]!] ?? []).map((c) => ({
          object: "payment", id: c.id, customer: "cus_R1", subscription: match[1], status: "PENDING",
          value: 29.9, dueDate: c.dueDate, billingType: "PIX", deleted: false,
        }));
        return Response.json({ object: "list", hasMore: false, totalCount: data.length, limit: 100, offset: 0, data });
      }
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;

    // Pendentes deixados por outros arquivos de teste não entram nas reservas deste (ficam esgotados).
    await sql("update webhook_events set attempts = billing_event_max_attempts() where provider = 'asaas' and processed_at is null");
    await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [OWNER, JSON.stringify({ business_name: "Salão Recuperação" })]);
    const [business] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [OWNER]);
    businessId = business!.id;
    asaasCharges.sub_R1 = [
      { id: "pay_R1", dueDate: D1 },
      { id: "pay_R2", dueDate: D2 },
    ];
  });

  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("CRON_SECRET ausente ou inválido: 401 e nada processado", async () => {
    await webhook(asaasBody("evt_R1", "PAYMENT_RECEIVED", { id: "pay_R1", subscription: "sub_R1", dueDate: D1, originalDueDate: D1 }));
    const before = await eventRow("evt_R1"); // sem vínculo ainda: pendente após a tentativa do webhook
    expect(before).toMatchObject({ processed_at: null, attempts: 1 });
    expect((await job(null)).status).toBe(401);
    expect((await job("Bearer errado")).status).toBe(401);
    expect((await job(CRON)).status).toBe(401); // sem o prefixo Bearer
    expect((await eventRow("evt_R1")).attempts).toBe(1);
  });

  it("webhook leve: entrega de outro evento não retoma pendentes antigos", async () => {
    await webhook(asaasBody("evt_X1", "PAYMENT_RECEIVED", { id: "pay_X1", subscription: "sub_OUTRA", dueDate: D1 }));
    expect((await eventRow("evt_R1")).attempts).toBe(1);
    expect((await eventRow("evt_X1")).attempts).toBe(1);
  });

  it("vínculo gravado depois: o job retoma, aplica e concede uma vez; nova execução não duplica", async () => {
    await sql(
      `update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_R1', provider_subscription_id = 'sub_R1',
              pending_plan = 'essencial' where business_id = $1`,
      [businessId],
    );
    const res = await job();
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ ok: true });
    expect(res.body.finished).toBeGreaterThanOrEqual(1);
    expect(await eventRow("evt_R1")).toMatchObject({ result: "applied", attempts: 2, lock_token: null, error: null });
    expect(await grants("pay_R1")).toBe(1);

    const again = await job();
    expect(again.status).toBe(200);
    expect((await eventRow("evt_R1")).attempts).toBe(2);
    expect(await grants("pay_R1")).toBe(1);
  });

  it("falha recuperável: uma tentativa por execução (sem queimar tentativas em lotes seguidos)", async () => {
    const attempts = (await eventRow("evt_X1")).attempts;
    const res = await job();
    expect(res.body).toMatchObject({ batches: 1 });
    expect((await eventRow("evt_X1")).attempts).toBe(attempts + 1);
    expect(await count("select 1 from billing_events_attention where external_id = 'evt_X1' and attention = 'retrying'")).toBe(1);
  });

  it("eventos do mesmo pagamento: o webhook não aplica o posterior antes do anterior pendente; o job aplica na ordem", async () => {
    const pack = { id: "pay_RP1", value: 8, dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-00000000d001` };
    faults.failApply = 1;
    expect((await webhook(asaasBody("evt_RP1_recv", "PAYMENT_RECEIVED", pack))).body).toMatchObject({ processed: false });
    const refund = await webhook(asaasBody("evt_RP1_ref", "PAYMENT_REFUNDED", pack));
    expect(refund.body).toMatchObject({ processed: false, result: null });
    expect((await eventRow("evt_RP1_ref")).attempts).toBe(0); // nem reservado

    await job();
    expect((await eventRow("evt_RP1_recv")).result).toBe("applied");
    expect((await eventRow("evt_RP1_ref")).processed_at).not.toBeNull();
    expect((await eventRow("evt_RP1_ref")).result).not.toBe("reconcile_refund_without_confirmation");
    expect(await sql("select status from payments where provider_payment_id = 'pay_RP1'")).toEqual([{ status: "refunded" }]);
    expect(await grants("pay_RP1")).toBe(1);
  });

  it("esgotado: o job não retoma; separado como exhausted; requeue manual devolve à fila e o job aplica", async () => {
    await webhook(asaasBody("evt_R2", "PAYMENT_RECEIVED", { id: "pay_R2", subscription: "sub_R2", customer: "cus_R2", dueDate: D2 }));
    await sql("update webhook_events set attempts = billing_event_max_attempts() - 1 where provider = 'asaas' and external_id = 'evt_R2'");
    await job();
    expect((await eventRow("evt_R2")).attempts).toBe(5);
    const res = await job();
    expect((await eventRow("evt_R2")).attempts).toBe(5); // não reservado de novo
    expect((res.body.attention as Record<string, number>).exhausted).toBeGreaterThanOrEqual(1);
    expect(await count("select 1 from billing_events_attention where external_id = 'evt_R2' and attention = 'exhausted'")).toBe(1);

    // Causa corrigida (outro negócio passa a ter a assinatura sub_R2), mas ainda esgotado: nada acontece.
    const OWNER2 = "00000000-0000-0000-0000-00000000c3d2";
    await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [OWNER2, JSON.stringify({ business_name: "Barbearia Recuperação" })]);
    await sql(
      `update subscriptions s set billing_provider = 'asaas', provider_customer_id = 'cus_R2', provider_subscription_id = 'sub_R2', pending_plan = 'essencial'
         from businesses b where b.id = s.business_id and b.owner_id = $1`,
      [OWNER2],
    );
    asaasCharges.sub_R2 = [{ id: "pay_R3", dueDate: spDate(-2, 2) }];
    await job();
    expect((await eventRow("evt_R2")).processed_at).toBeNull();

    const requeued = await sql<{ ok: boolean }>("select requeue_billing_event($1) as ok", [(await eventRow("evt_R2")).id]);
    expect(requeued).toEqual([{ ok: true }]);
    await job();
    expect(await eventRow("evt_R2")).toMatchObject({ result: "applied", attempts: 1 });
    expect(await grants("pay_R2")).toBe(1);
    expect(await count("select 1 from billing_events_attention where external_id = 'evt_R2'")).toBe(0);
  });

  it("conciliação manual: concluído com reconcile_* fica separado e não é reprocessado", async () => {
    const pack = { id: "pay_RP2", value: 8, dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-00000000d002` };
    const res = await webhook(asaasBody("evt_RP2_ref", "PAYMENT_REFUNDED", pack));
    expect(res.body).toMatchObject({ processed: true, result: "reconcile_refund_without_confirmation" });
    await job();
    expect((await eventRow("evt_RP2_ref")).attempts).toBe(1);
    expect(await count("select 1 from billing_events_attention where external_id = 'evt_RP2_ref' and attention = 'reconciliation'")).toBe(1);
  });

  it("nenhum crédito duplicado", async () => {
    expect(await count("select payment_id from credit_grants where payment_id is not null group by payment_id having count(*) > 1")).toBe(0);
    expect(await count("select business_id, period_start from credit_grants where source = 'plan_cycle' group by 1, 2 having count(*) > 1")).toBe(0);
  });
});
