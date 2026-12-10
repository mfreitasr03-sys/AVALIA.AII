// Compra de pacotes (C4e) de ponta a ponta: purchasePack → funções SQL → createCharge no Asaas simulado
// (asaas.ts real) → webhook da C3c → apply_payment_event → concessão pack. Interrupções: resposta
// perdida após criar (incerto) e recusa comprovada — a cobrança nunca é duplicada.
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

// ---------------------------------------------------------------- Asaas simulado
type Charge = {
  id: string;
  customer: string;
  value: number;
  dueDate: string;
  billingType: string;
  externalReference: string;
};
const asaas = {
  charges: [] as Charge[],
  seq: 0,
  posts: [] as string[],
  bodies: [] as Record<string, unknown>[],
  /** Próximo POST /payments: cria e perde a resposta (lose) ou recusa antes de criar (refuse). */
  fault: null as "lose" | "refuse" | null,
  /** Busca sem consistência imediata (como o Asaas real): cobrança criada com a resposta perdida
   * fica oculta das próximas buscas — é o que torna a criação "incerta" de verdade. */
  hidden: new Map<string, number>(),
};
function visible(id: string) {
  const left = asaas.hidden.get(id) ?? 0;
  if (left <= 0) return true;
  asaas.hidden.set(id, left - 1);
  return false;
}
function chargeDto(c: Charge) {
  return {
    object: "payment",
    id: c.id,
    customer: c.customer,
    subscription: null,
    status: "PENDING",
    value: c.value,
    dueDate: c.dueDate,
    billingType: c.billingType,
    invoiceUrl: `https://sandbox.asaas.com/i/${c.id}`,
    externalReference: c.externalReference,
    deleted: false,
  };
}
function asaasHandler(url: URL, init?: RequestInit): Response {
  const path = url.pathname.replace(/^\/v3/, "");
  const method = init?.method ?? "GET";
  const list = (data: unknown[]) => Response.json({ object: "list", hasMore: false, totalCount: data.length, limit: 100, offset: 0, data });
  if (method === "POST" && path === "/payments") {
    asaas.posts.push(path);
    const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
    asaas.bodies.push(body);
    const fault = asaas.fault;
    asaas.fault = null;
    if (fault === "refuse") {
      return Response.json({ errors: [{ code: "invalid_customer", description: "cliente inválido (simulado)" }] }, { status: 400 });
    }
    const c: Charge = {
      id: `pay_E4_${++asaas.seq}`,
      customer: String(body.customer),
      value: Number(body.value),
      dueDate: String(body.dueDate),
      billingType: String(body.billingType),
      externalReference: String(body.externalReference),
    };
    asaas.charges.push(c);
    if (fault === "lose") {
      asaas.hidden.set(c.id, 1); // a busca logo após a criação ainda não a enxerga
      throw new TypeError("fetch failed (simulado, resposta perdida após criar)");
    }
    return Response.json(chargeDto(c));
  }
  if (method === "GET" && path === "/payments") {
    const ref = url.searchParams.get("externalReference");
    return list(asaas.charges.filter((c) => c.externalReference === ref && visible(c.id)).map(chargeDto));
  }
  const m = path.match(/^\/payments\/([^/]+)$/);
  if (method === "GET" && m) {
    const c = asaas.charges.find((x) => x.id === m[1]);
    return c ? Response.json(chargeDto(c)) : new Response("Not found", { status: 404 });
  }
  return new Response("Not found", { status: 404 });
}

// ---------------------------------------------------------------- utilitários
let pool: Pool;
async function sql<T extends Record<string, unknown> = Record<string, unknown>>(text: string, values: unknown[] = []) {
  return (await pool.query<T>(text, values)).rows;
}
let n = 0;
async function newBusiness(withCustomer = true) {
  const owner = `00000000-0000-0000-0000-0000e4e${String(++n).padStart(5, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão C4e ${n}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  await sql(
    "update subscriptions set billing_provider = 'asaas', provider_customer_id = $2, status = 'active', plan = 'essencial' where business_id = $1",
    [b!.id, withCustomer ? `cus_E4_${n}` : null],
  );
  return { businessId: b!.id, customerId: `cus_E4_${n}` };
}
async function purchase(businessId: string) {
  const { purchasePack } = await import("@/lib/billing/pack-purchase");
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const { getBillingProvider } = await import("@/lib/billing");
  return purchasePack(createAdminClient(), () => getBillingProvider(), { businessId, plan: "essencial", method: "pix" });
}
async function reconcile(purchaseId: string) {
  const { reconcilePackPurchase } = await import("@/lib/billing/pack-purchase");
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const { getBillingProvider } = await import("@/lib/billing");
  return reconcilePackPurchase(createAdminClient(), () => getBillingProvider(), purchaseId);
}
async function purchaseRow(businessId: string) {
  const rows = await sql<{ id: string; status: string; provider_charge_id: string | null; charge_create_started_at: Date | null }>(
    "select id::text, status, provider_charge_id, charge_create_started_at from pack_purchases where business_id = $1 order by created_at, id",
    [businessId],
  );
  return rows;
}
async function packGrants(businessId: string) {
  return sql<{ quantity: number; remaining: number }>(
    "select quantity, remaining from credit_grants where business_id = $1 and source = 'pack'",
    [businessId],
  );
}
const spToday = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

function asaasBody(id: string, event: string, payment: Record<string, unknown>) {
  return {
    id,
    event,
    dateCreated: "2026-12-07 10:15:00",
    payment: {
      object: "payment",
      customer: "cus_E4_1",
      value: 8,
      billingType: "CREDIT_CARD",
      status: "RECEIVED",
      dueDate: spToday(),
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

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("compra de pacotes (C4e)", () => {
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
  });

  beforeEach(() => {
    asaas.fault = null;
    asaas.hidden.clear();
  });

  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("caminho feliz: uma cobrança criada com a referência da compra; pagamento confirmado concede o pacote uma única vez", async () => {
    const { businessId, customerId } = await newBusiness();
    const postsBefore = asaas.posts.length;
    const res = await purchase(businessId);
    expect(res.status).toBe("charged");
    if (res.status !== "charged") return;
    expect(asaas.posts.length - postsBefore).toBe(1); // UMA criação no provedor
    const body = asaas.bodies[asaas.bodies.length - 1]!;
    expect(body).toMatchObject({ customer: customerId, value: 8, billingType: "PIX", dueDate: spToday() });
    expect(body.externalReference).toBe(`pack:${businessId}:${res.purchaseId}`);
    expect(res.checkoutUrl).toBe(`https://sandbox.asaas.com/i/${res.chargeId}`);
    const rows = await purchaseRow(businessId);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ id: res.purchaseId, status: "charged", provider_charge_id: res.chargeId, charge_create_started_at: null });

    // Pagamento confirmado (webhook): concessão pack de 5 créditos, uma única vez.
    const payment = { id: res.chargeId, customer: customerId, externalReference: `pack:${businessId}:${res.purchaseId}` };
    expect((await webhook(asaasBody("evt_E4_1_conf", "PAYMENT_RECEIVED", payment))).body).toMatchObject({ processed: true, result: "applied" });
    expect(await packGrants(businessId)).toEqual([{ quantity: 5, remaining: 5 }]);
    const [pay] = await sql<{ kind: string; status: string }>(
      "select kind::text, status::text from payments where provider_payment_id = $1",
      [res.chargeId],
    );
    expect(pay).toMatchObject({ kind: "pack", status: "paid" });
    // Reentrega do mesmo pagamento (outro evento): duplicate, sem segunda concessão.
    expect((await webhook(asaasBody("evt_E4_1_dup", "PAYMENT_RECEIVED", payment))).body).toMatchObject({ processed: true, result: "duplicate" });
    expect(await packGrants(businessId)).toHaveLength(1);
  });

  it("criação incerta (resposta perdida após criar): unconfirmed sem duplicar; a retomada vincula a MESMA cobrança", async () => {
    const { businessId } = await newBusiness();
    asaas.fault = "lose";
    const postsBefore = asaas.posts.length;
    const chargesBefore = asaas.charges.length;
    const res = await purchase(businessId);
    expect(res.status).toBe("unconfirmed");
    if (res.status !== "unconfirmed") return;
    expect(asaas.posts.length - postsBefore).toBe(1); // uma única tentativa de criação
    expect(asaas.charges.length - chargesBefore).toBe(1); // a cobrança existe no provedor…
    const rows = await purchaseRow(businessId);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ id: res.purchaseId, status: "pending", provider_charge_id: null });
    expect(rows[0]!.charge_create_started_at).not.toBeNull(); // …mas o marcador impede criar outra

    // Nova tentativa de compra: reaproveita a mesma compra e NÃO cria de novo (a busca acha e vincula).
    const retry = await purchase(businessId);
    expect(retry.status).toBe("charged");
    if (retry.status !== "charged") return;
    expect(retry.purchaseId).toBe(res.purchaseId);
    expect(asaas.posts.length - postsBefore).toBe(1); // continua um único POST
    expect((await purchaseRow(businessId))[0]).toMatchObject({ status: "charged", provider_charge_id: retry.chargeId });
  });

  it("retomada pela reconciliação (job): compra incerta é vinculada sem nova criação", async () => {
    const { businessId } = await newBusiness();
    asaas.fault = "lose";
    const postsBefore = asaas.posts.length;
    const res = await purchase(businessId);
    expect(res.status).toBe("unconfirmed");
    if (res.status !== "unconfirmed") return;
    const rec = await reconcile(res.purchaseId);
    expect(rec.status).toBe("linked");
    expect(asaas.posts.length - postsBefore).toBe(1);
    expect((await purchaseRow(businessId))[0]).toMatchObject({ status: "charged" });
    // E de novo: already_charged, sem efeito.
    expect((await reconcile(res.purchaseId)).status).toBe("already_charged");
  });

  it("recusa comprovada do provedor: compra failed sem resíduo; a compra seguinte conclui com outra referência", async () => {
    const { businessId } = await newBusiness();
    asaas.fault = "refuse";
    const chargesBefore = asaas.charges.length;
    const res = await purchase(businessId);
    expect(res).toMatchObject({ status: "refused", reason: "provider_refused" });
    expect(asaas.charges.length - chargesBefore).toBe(0); // nada foi criado no provedor
    let rows = await purchaseRow(businessId);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ status: "failed", provider_charge_id: null, charge_create_started_at: null });

    const second = await purchase(businessId);
    expect(second.status).toBe("charged");
    if (second.status !== "charged") return;
    expect(second.purchaseId).not.toBe(rows[0]!.id); // outra linha, outra referência
    rows = await purchaseRow(businessId);
    expect(rows).toHaveLength(2);
    expect(rows[1]).toMatchObject({ id: second.purchaseId, status: "charged" });
  });

  it("webhook antes do vínculo: o evento fica pendente e a concessão sai quando a compra é vinculada e o job retoma", async () => {
    const { businessId, customerId } = await newBusiness();
    asaas.fault = "lose";
    const res = await purchase(businessId);
    expect(res.status).toBe("unconfirmed");
    if (res.status !== "unconfirmed") return;
    const charge = asaas.charges[asaas.charges.length - 1]!;
    // O pagamento é confirmado ANTES de a compra ser vinculada localmente: resolveTarget encontra o
    // negócio pela referência e confere o cliente em subscriptions — a concessão não depende do
    // vínculo em pack_purchases, e sai uma única vez.
    const payment = { id: charge.id, customer: customerId, externalReference: `pack:${businessId}:${res.purchaseId}` };
    expect((await webhook(asaasBody("evt_E4_5_conf", "PAYMENT_RECEIVED", payment))).body).toMatchObject({ processed: true, result: "applied" });
    expect(await packGrants(businessId)).toEqual([{ quantity: 5, remaining: 5 }]);
    const rec = await reconcile(res.purchaseId);
    expect(rec.status).toBe("linked");
    expect(await packGrants(businessId)).toHaveLength(1); // vincular depois não concede de novo
  });

  it("sem cliente vinculado no provedor: refused no_customer, nenhuma chamada ao Asaas", async () => {
    const { businessId } = await newBusiness(false);
    const postsBefore = asaas.posts.length;
    expect(await purchase(businessId)).toMatchObject({ status: "refused", reason: "no_customer" });
    expect(asaas.posts.length).toBe(postsBefore);
    expect(await purchaseRow(businessId)).toHaveLength(0);
  });
});
