// Webhook do Asaas de ponta a ponta (C3c): rota → webhook_events → fila → apply_payment_event.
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
  ASAAS_API_KEY: "$aact_hmlg_chave-de-teste",
  ASAAS_BASE_URL: `${ASAAS_ORIGIN}/v3`,
  ASAAS_WEBHOOK_TOKEN: TOKEN,
});

const OWNER = "00000000-0000-0000-0000-00000000c3c1";
let pool: Pool;
let businessId = "";
const faults = { failApply: 0 };
/** Cobranças já geradas por assinatura, como o Asaas devolveria em GET /subscriptions/{id}/payments. */
const asaasCharges: Record<string, { id: string; dueDate: string }[]> = {};
/** Próximo vencimento por assinatura, como o Asaas devolveria em GET /subscriptions/{id} (D2: fim do ciclo vigente). */
const asaasNextDueDate: Record<string, string | null> = {};
const asaasCalls: string[] = [];
/** Assinaturas que o Asaas responde com 404 (ex.: removidas). */
const asaasMissing = new Set<string>();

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
const D1 = spDate(-3);
const D2 = spDate(-3, 1);

/** Corpo do Asaas com os dados pessoais que ele traz (que não podem ser persistidos). */
function asaasBody(id: string, event: string, payment: Record<string, unknown>) {
  return {
    id,
    event,
    dateCreated: "2026-12-05 10:15:00",
    account: { id: "acc_1", ownerId: "own_1" },
    payment: {
      object: "payment",
      customer: "cus_W1",
      value: 29.9,
      netValue: 28.41,
      billingType: "PIX",
      status: "RECEIVED",
      description: "Salão da Ana — Essencial",
      customerName: "Ana Souza",
      email: "ana@salao.test",
      cpfCnpj: "12345678909",
      creditCard: { creditCardNumber: "4444", creditCardToken: "tok_SECRETO" },
      pixTransaction: { endToEndId: "E2E_PIX", payer: { name: "Ana Souza", cpfCnpj: "12345678909" } },
      ...payment,
    },
  };
}

async function webhook(body: unknown, token: string | null = TOKEN, raw?: string) {
  const { POST } = await import("@/app/api/webhooks/asaas/route");
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (token !== null) headers["asaas-access-token"] = token;
  const res = await POST(
    new NextRequest("https://app.avalia.test/api/webhooks/asaas", { method: "POST", body: raw ?? JSON.stringify(body), headers }),
  );
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}

async function eventRow(externalId: string) {
  const [row] = await sql<{
    processed_at: Date | null;
    result: string | null;
    error: string | null;
    attempts: number;
    lock_token: string | null;
    locked_until: Date | null;
    payload_text: string;
  }>(
    "select processed_at, result, error, attempts, lock_token, locked_until, payload::text as payload_text from webhook_events where provider = 'asaas' and external_id = $1",
    [externalId],
  );
  return row;
}
async function count(text: string, values: unknown[] = []) {
  const [row] = await sql<{ n: number }>(`select count(*)::int as n from (${text}) q`, values);
  return row!.n;
}
const asaasEvents = () => count("select 1 from webhook_events where provider = 'asaas'");

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("webhook Asaas: rota → fila → apply_payment_event", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) {
        if (faults.failApply > 0 && url.pathname.endsWith("/rpc/apply_payment_event")) {
          faults.failApply -= 1;
          return Response.json({ code: "08006", message: "conexão com o banco perdida (simulada)" }, { status: 503 });
        }
        return fakeSupabase(input, init);
      }
      if (url.origin === ASAAS_ORIGIN) {
        asaasCalls.push(url.pathname);
        // E7 (A-5): resolveCycle consulta a assinatura quando a listagem não traz cobrança posterior.
        const sub = url.pathname.match(/^\/v3\/subscriptions\/([^/]+)$/);
        if (sub) {
          if (asaasMissing.has(sub[1]!)) return new Response("Not found", { status: 404 });
          return Response.json({
            object: "subscription",
            id: sub[1],
            customer: "cus_W1",
            billingType: "PIX",
            value: 29.9,
            nextDueDate: asaasNextDueDate[sub[1]!] ?? null,
            cycle: "MONTHLY",
            status: "ACTIVE",
            description: "Salão da Ana — Essencial",
            endDate: null,
          });
        }
        const match = url.pathname.match(/^\/v3\/subscriptions\/([^/]+)\/payments$/);
        if (!match || asaasMissing.has(match[1]!)) return new Response("Not found", { status: 404 });
        const charges = (asaasCharges[match[1]!] ?? []).map((c) => ({
          object: "payment",
          id: c.id,
          customer: "cus_W1",
          subscription: match[1],
          status: "PENDING",
          value: 29.9,
          dueDate: c.dueDate,
          billingType: "PIX",
          deleted: false,
        }));
        return Response.json({ object: "list", hasMore: false, totalCount: charges.length, limit: 100, offset: 0, data: charges });
      }
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;

    await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [OWNER, JSON.stringify({ business_name: "Salão Webhook" })]);
    const [business] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [OWNER]);
    businessId = business!.id;
    // Vínculo que a ação de assinar (C4) grava: cliente e assinatura no Asaas e o plano escolhido.
    await sql(
      `update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_W1', provider_subscription_id = 'sub_W1',
              pending_plan = 'essencial' where business_id = $1`,
      [businessId],
    );
    asaasCharges.sub_W1 = [
      { id: "pay_W1", dueDate: D1 },
      { id: "pay_W2", dueDate: D2 },
    ];
    // Próximo ciclo da assinatura: D3 (spDate(-3, 2)); o teste da A-5 o altera para o caso negativo.
    asaasNextDueDate.sub_W1 = spDate(-3, 2);
  });

  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("token ausente ou inválido: 401, nada gravado", async () => {
    const before = await asaasEvents();
    const body = asaasBody("evt_auth", "PAYMENT_RECEIVED", { id: "pay_auth", subscription: "sub_W1", dueDate: D1 });
    expect((await webhook(body, null)).status).toBe(401);
    expect((await webhook(body, "token-errado")).status).toBe(401);
    expect((await webhook(body, `${TOKEN}x`)).status).toBe(401);
    expect(await asaasEvents()).toBe(before);
  });

  it("sem ASAAS_WEBHOOK_TOKEN configurado: 503 (nunca aceita sem token)", async () => {
    const saved = process.env.ASAAS_WEBHOOK_TOKEN;
    delete process.env.ASAAS_WEBHOOK_TOKEN;
    try {
      expect((await webhook({ id: "evt_x", event: "PAYMENT_RECEIVED" }, "")).status).toBe(503);
    } finally {
      process.env.ASAAS_WEBHOOK_TOKEN = saved;
    }
  });

  it("payload inválido: 400, nada gravado", async () => {
    const before = await asaasEvents();
    expect((await webhook(null, TOKEN, "{nao é json")).status).toBe(400);
    expect((await webhook({ id: "evt_sem_payment", event: "PAYMENT_RECEIVED" })).status).toBe(400);
    expect((await webhook(asaasBody("evt_sem_valor", "PAYMENT_RECEIVED", { id: "pay_x", value: undefined, dueDate: D1 }))).status).toBe(400);
    expect(await asaasEvents()).toBe(before);
  });

  it("evento irrelevante e Pix confirmado (aguardando recebimento): 200 sem gravar", async () => {
    const before = await asaasEvents();
    expect((await webhook({ id: "evt_created", event: "PAYMENT_CREATED", payment: {} })).body).toMatchObject({ ignored: true, kind: "ignored" });
    expect((await webhook(asaasBody("evt_pix_conf", "PAYMENT_CONFIRMED", { id: "pay_W1", subscription: "sub_W1", dueDate: D1 }))).body).toMatchObject({
      ignored: true,
      kind: "recorded",
    });
    expect(await asaasEvents()).toBe(before);
  });

  it("Pix recebido da assinatura: grava, processa e concede a cota do ciclo (fim = próxima cobrança do Asaas)", async () => {
    const res = await webhook(asaasBody("evt_W1_received", "PAYMENT_RECEIVED", { id: "pay_W1", subscription: "sub_W1", dueDate: D1, originalDueDate: D1 }));
    expect(res).toMatchObject({ status: 200, body: { received: true, duplicate: false, processed: true, result: "applied" } });
    expect(asaasCalls).toContain("/v3/subscriptions/sub_W1/payments");
    const row = await eventRow("evt_W1_received");
    expect(row).toMatchObject({ result: "applied", attempts: 1, lock_token: null, locked_until: null, error: null });
    const [grant] = await sql<{ quantity: number; valid_from: Date; expires_at: Date }>(
      `select g.quantity, g.valid_from, g.expires_at from credit_grants g join payments p on p.id = g.payment_id
        where p.provider_payment_id = 'pay_W1'`,
    );
    expect(grant!.quantity).toBe(20);
    expect(await sql("select (($1::date)::timestamp at time zone 'America/Sao_Paulo') = $2::timestamptz as ok", [D1, grant!.valid_from])).toEqual([{ ok: true }]);
    expect(await sql("select (($1::date)::timestamp at time zone 'America/Sao_Paulo') = $2::timestamptz as ok", [D2, grant!.expires_at])).toEqual([{ ok: true }]);
  });

  it("nenhum dado pessoal persistido (payload só com metadados financeiros)", async () => {
    const rows = await sql<{ payload_text: string; error: string | null }>(
      "select payload::text as payload_text, coalesce(error, '') as error from webhook_events where provider = 'asaas'",
    );
    expect(rows.length).toBeGreaterThan(0);
    for (const { payload_text, error } of rows) {
      for (const secret of ["Ana Souza", "ana@salao.test", "12345678909", "tok_SECRETO", "4444", "E2E_PIX", "Salão da Ana", "acc_1", "netValue", "28.41"]) {
        expect(payload_text).not.toContain(secret);
        expect(error ?? "").not.toContain(secret);
      }
    }
    expect(JSON.parse((await eventRow("evt_W1_received"))!.payload_text)).toEqual({
      kind: "financial",
      action: "confirmed",
      reason: null,
      payment_id: "pay_W1",
      customer_id: "cus_W1",
      subscription_id: "sub_W1",
      method: "pix",
      amount_cents: 2990,
      due_date: D1,
      original_due_date: D1,
      external_reference: null,
      occurred_at: "2026-12-05 10:15:00",
    });
  });

  it("idempotência por evento: mesmo id → duplicate, sem nova concessão", async () => {
    const body = asaasBody("evt_W1_received", "PAYMENT_RECEIVED", { id: "pay_W1", subscription: "sub_W1", dueDate: D1, originalDueDate: D1 });
    expect((await webhook(body)).body).toMatchObject({ duplicate: true, processed: true, result: "applied" });
    expect(await count("select 1 from webhook_events where provider = 'asaas' and external_id = 'evt_W1_received'")).toBe(1);
    expect(await count("select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_W1'")).toBe(1);
  });

  it("cartão: CONFIRMED concede; RECEIVED do mesmo pagamento (outro evento) não duplica", async () => {
    const pack = { id: "pay_PK1", value: 8, billingType: "CREDIT_CARD", dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-000000000001` };
    expect((await webhook(asaasBody("evt_PK1_conf", "PAYMENT_CONFIRMED", pack))).body).toMatchObject({ processed: true, result: "applied" });
    expect((await webhook(asaasBody("evt_PK1_recv", "PAYMENT_RECEIVED", pack))).body).toMatchObject({ processed: true, result: "duplicate" });
    expect(await count("select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_PK1'")).toBe(1);
    const [g] = await sql<{ quantity: number }>("select g.quantity from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_PK1'");
    expect(g!.quantity).toBe(5);
  });

  it("dateCreated sem fuso é convertido explicitamente de America/Sao_Paulo (paid_at)", async () => {
    const local = new Intl.DateTimeFormat("sv-SE", {
      timeZone: "America/Sao_Paulo",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
    }).format(new Date(Date.now() - 3_600_000)); // "YYYY-MM-DD HH:mm:ss", uma hora atrás
    const body = {
      ...asaasBody("evt_PK2", "PAYMENT_RECEIVED", { id: "pay_PK2", value: 8, dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-000000000002` }),
      dateCreated: local,
    };
    expect((await webhook(body)).body).toMatchObject({ result: "applied" });
    const [row] = await sql<{ diff: number }>(
      "select abs(extract(epoch from paid_at - ($1::timestamp at time zone 'America/Sao_Paulo')))::int as diff from payments where provider_payment_id = 'pay_PK2'",
      [local],
    );
    expect(row!.diff).toBe(0);
  });

  it("fora de ordem: estorno antes da confirmação não concede depois", async () => {
    const pack = { id: "pay_PK3", value: 8, dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-000000000003` };
    expect((await webhook(asaasBody("evt_PK3_ref", "PAYMENT_REFUNDED", pack))).body).toMatchObject({ result: "reconcile_refund_without_confirmation" });
    expect((await webhook(asaasBody("evt_PK3_recv", "PAYMENT_RECEIVED", pack))).body).toMatchObject({ result: "ignored_stale" });
    expect(await count("select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_PK3'")).toBe(0);
  });

  it("reembolso parcial e disputa: conciliação, sem alterar créditos", async () => {
    const before = await sql("select id, remaining from credit_grants where business_id = $1 order by id", [businessId]);
    const pack = { id: "pay_PK1", value: 8, billingType: "CREDIT_CARD", dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-000000000001` };
    expect((await webhook(asaasBody("evt_PK1_partial", "PAYMENT_PARTIALLY_REFUNDED", pack))).body).toMatchObject({ result: "reconcile_partial_refund" });
    expect((await webhook(asaasBody("evt_PK1_cb", "PAYMENT_CHARGEBACK_REQUESTED", pack))).body).toMatchObject({ result: "reconcile_dispute_requested" });
    expect(await sql("select id, remaining from credit_grants where business_id = $1 order by id", [businessId])).toEqual(before);
    expect(await sql("select status from payments where provider_payment_id = 'pay_PK1'")).toEqual([{ status: "paid" }]);
    const attention = await sql<{ external_id: string; attention: string }>(
      "select external_id, attention from billing_events_attention where external_id in ('evt_PK1_partial', 'evt_PK1_cb') order by external_id",
    );
    expect(attention).toEqual([
      { external_id: "evt_PK1_cb", attention: "reconciliation" },
      { external_id: "evt_PK1_partial", attention: "reconciliation" },
    ]);
  });

  it("sem vínculo financeiro: fica pendente (sem pagamento nem crédito) e visível para conciliação", async () => {
    const unknownSub = await webhook(asaasBody("evt_unlinked_sub", "PAYMENT_RECEIVED", { id: "pay_U1", subscription: "sub_DESCONHECIDA", dueDate: D1 }));
    expect(unknownSub).toMatchObject({ status: 200, body: { received: true, processed: false, result: null } });
    const noRef = await webhook(asaasBody("evt_unlinked_pack", "PAYMENT_RECEIVED", { id: "pay_U2", value: 8, dueDate: D1, externalReference: "texto livre de alguém" }));
    expect(noRef.body).toMatchObject({ processed: false });
    for (const id of ["evt_unlinked_sub", "evt_unlinked_pack"]) {
      const row = await eventRow(id);
      expect(row).toMatchObject({ processed_at: null, result: null, lock_token: null, locked_until: null });
      expect(row!.error).toMatch(/vínculo|referência/);
    }
    expect(JSON.parse((await eventRow("evt_unlinked_pack"))!.payload_text).external_reference).toBeNull(); // texto livre não é guardado
    expect(await count("select 1 from payments where provider_payment_id in ('pay_U1', 'pay_U2')")).toBe(0);
    expect(await count("select 1 from billing_events_attention where external_id in ('evt_unlinked_sub', 'evt_unlinked_pack') and attention = 'retrying'")).toBe(2);
  });

  it("cliente diferente do vinculado: rejected_customer_mismatch, sem crédito", async () => {
    const res = await webhook(asaasBody("evt_wrong_customer", "PAYMENT_RECEIVED", { id: "pay_PK9", customer: "cus_OUTRO", value: 8, dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-000000000009` }));
    expect(res.body).toMatchObject({ processed: true, result: "rejected_customer_mismatch" });
    expect(await count("select 1 from payments where provider_payment_id = 'pay_PK9'")).toBe(0);
  });

  it("A-5 negativo: listagem sem cobrança posterior e nextDueDate sem ciclo posterior — fica pendente (não presume data)", async () => {
    // A cobrança seguinte (D3) ainda não foi gerada e o nextDueDate da assinatura não aponta para depois de D2.
    asaasNextDueDate.sub_W1 = D2;
    try {
      const res = await webhook(asaasBody("evt_W2_received", "PAYMENT_RECEIVED", { id: "pay_W2", subscription: "sub_W1", dueDate: D2, originalDueDate: D2 }));
      expect(res.body).toMatchObject({ processed: false });
      expect(asaasCalls).toContain("/v3/subscriptions/sub_W1"); // o fallback consultou a assinatura
      expect((await eventRow("evt_W2_received"))!.error).toMatch(/próxima cobrança/);
      expect(await count("select 1 from payments where provider_payment_id = 'pay_W2'")).toBe(0);
    } finally {
      asaasNextDueDate.sub_W1 = spDate(-3, 2);
    }
  });

  it("falha de processamento: evento gravado antes do 200 e mantido pendente; a próxima entrega retoma", async () => {
    asaasCharges.sub_W1!.push({ id: "pay_W3", dueDate: spDate(-3, 2) }); // agora a cobrança seguinte à W2 existe
    faults.failApply = 10; // banco indisponível para apply_payment_event durante esta entrega
    const body = asaasBody("evt_W2_received", "PAYMENT_RECEIVED", { id: "pay_W2", subscription: "sub_W1", dueDate: D2, originalDueDate: D2 });
    const failed = await webhook(body);
    expect(failed).toMatchObject({ status: 200, body: { received: true, duplicate: true, processed: false } });
    const pending = await eventRow("evt_W2_received");
    expect(pending).toMatchObject({ processed_at: null, result: null, lock_token: null });
    expect(pending!.error).toMatch(/apply_payment_event falhou \(08006\)/);
    faults.failApply = 0;

    const retried = await webhook(body); // reentrega do mesmo evento o retoma (outros pendentes: job da C3d)
    expect(retried.body).toMatchObject({ duplicate: true, processed: true, result: "applied" });
    expect(await count("select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = 'pay_W2'")).toBe(1);
  });

  it("lock token: evento reservado por outro processador não é concluído nem liberado pelo webhook", async () => {
    const pack = { id: "pay_PK4", value: 8, dueDate: D1, externalReference: `pack:${businessId}:00000000-0000-4000-8000-000000000004` };
    // Outro processador (ex.: job) reserva os pendentes primeiro e ainda está trabalhando.
    await sql(
      `insert into webhook_events (provider, external_id, event_type, payload)
       values ('asaas', 'evt_PK4', 'PAYMENT_RECEIVED', $1::jsonb)`,
      [
        JSON.stringify({
          kind: "financial", action: "confirmed", reason: null, payment_id: "pay_PK4", customer_id: "cus_W1", subscription_id: null,
          method: "pix", amount_cents: 800, due_date: D1, original_due_date: null, external_reference: `pack:${businessId}:00000000-0000-4000-8000-000000000004`, occurred_at: null,
        }),
      ],
    );
    const [other] = await sql<{ lock_token: string }>("select lock_token from claim_billing_events(100) where external_id = 'evt_PK4'");
    expect(other?.lock_token).toBeTruthy();

    const res = await webhook(asaasBody("evt_PK4", "PAYMENT_RECEIVED", pack)); // reentrega enquanto o outro trabalha
    expect(res.body).toMatchObject({ duplicate: true, processed: false });
    const row = await eventRow("evt_PK4");
    expect(row).toMatchObject({ processed_at: null, lock_token: other!.lock_token });
    expect(row!.locked_until).not.toBeNull();
    expect(await count("select 1 from payments where provider_payment_id = 'pay_PK4'")).toBe(0);

    // O dono da reserva conclui com o próprio token; o webhook não interferiu.
    expect(await sql("select finish_billing_event((select id from webhook_events where external_id = 'evt_PK4'), $1, 'applied') as ok", [other!.lock_token])).toEqual([
      { ok: true },
    ]);
  });

  // ---------------------------------------------------------------- ciclo de pagamento já registrado
  const grantsOf = (paymentId: string) =>
    count("select 1 from credit_grants g join payments p on p.id = g.payment_id where p.provider_payment_id = $1", [paymentId]);
  async function cycleOf(paymentId: string) {
    const [row] = await sql<{ start: string; end: string; status: string }>(
      `select to_char(period_start at time zone 'America/Sao_Paulo', 'YYYY-MM-DD') as start,
              to_char(period_end at time zone 'America/Sao_Paulo', 'YYYY-MM-DD') as end, status::text as status
         from payments where provider_payment_id = $1`,
      [paymentId],
    );
    return row;
  }

  it("pagamento já registrado: estorno aplicado com a listagem vazia (usa o ciclo gravado, sem consultar o Asaas)", async () => {
    expect(await cycleOf("pay_W1")).toEqual({ start: D1, end: D2, status: "paid" });
    asaasCharges.sub_W1 = []; // assinatura removida: o Asaas não lista mais as cobranças
    const callsBefore = asaasCalls.length;
    const res = await webhook(asaasBody("evt_W1_refund", "PAYMENT_REFUNDED", { id: "pay_W1", subscription: "sub_W1", dueDate: D1, originalDueDate: D1 }));
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(asaasCalls.length).toBe(callsBefore);
    expect(await cycleOf("pay_W1")).toEqual({ start: D1, end: D2, status: "refunded" });
    const [revoke] = await sql<{ n: number }>(
      `select count(*)::int as n from credit_ledger l join credit_grants g on g.id = l.grant_id join payments p on p.id = g.payment_id
        where p.provider_payment_id = 'pay_W1' and l.entry_type = 'revoke'`,
    );
    expect(revoke!.n).toBe(1);
    expect(await grantsOf("pay_W1")).toBe(1);
  });

  it("pagamento já registrado: estorno aplicado com a listagem respondendo 404", async () => {
    asaasMissing.add("sub_W1");
    expect(await cycleOf("pay_W2")).toMatchObject({ status: "paid" });
    const res = await webhook(asaasBody("evt_W2_refund", "PAYMENT_REFUNDED", { id: "pay_W2", subscription: "sub_W1", dueDate: D2, originalDueDate: D2 }));
    expect(res.body).toMatchObject({ processed: true, result: "applied" });
    expect(await cycleOf("pay_W2")).toMatchObject({ status: "refunded" });
    expect(await grantsOf("pay_W2")).toBe(1);
  });

  it("ciclo preservado: evento com vencimento diferente para pagamento existente usa o ciclo gravado (não muda nem é rejeitado)", async () => {
    const before = await cycleOf("pay_W2");
    const shifted = spDate(-1, 1); // vencimento "remarcado" no corpo do evento
    const res = await webhook(asaasBody("evt_W2_refund_again", "PAYMENT_REFUNDED", { id: "pay_W2", subscription: "sub_W1", dueDate: shifted, originalDueDate: shifted }));
    expect(res.body).toMatchObject({ processed: true, result: "duplicate" });
    expect(await cycleOf("pay_W2")).toEqual(before);
  });

  it("pagamento novo continua dependendo da consulta ao Asaas (404 → pendente, sem pagamento nem crédito)", async () => {
    const callsBefore = asaasCalls.length;
    const res = await webhook(asaasBody("evt_W5_received", "PAYMENT_RECEIVED", { id: "pay_W5", subscription: "sub_W1", dueDate: spDate(-3, 4), originalDueDate: spDate(-3, 4) }));
    expect(res.body).toMatchObject({ processed: false });
    expect(asaasCalls.length).toBe(callsBefore + 1);
    expect((await eventRow("evt_W5_received"))!.error).toMatch(/listSubscriptionCharges: not_found \(HTTP 404\)/);
    expect(await count("select 1 from payments where provider_payment_id = 'pay_W5'")).toBe(0);
    asaasMissing.delete("sub_W1");
  });

  it("nenhum cenário gerou crédito duplicado", async () => {
    expect(await count("select payment_id from credit_grants where payment_id is not null group by payment_id having count(*) > 1")).toBe(0);
    expect(await count("select business_id, period_start from credit_grants where source = 'plan_cycle' group by 1, 2 having count(*) > 1")).toBe(0);
  });
});
