// Início da assinatura (C4a) de ponta a ponta: startSubscription → funções SQL → cliente Asaas real (asaas.ts)
// contra um Asaas simulado em memória → webhook da C3c → fila (C3d). Interrupções em cada passo.
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { NextRequest } from "next/server";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL;
const SUPABASE_URL = "http://supabase.test";
const ASAAS_ORIGIN = "https://api-sandbox.asaas.com";
const TOKEN = "token-do-webhook-asaas-com-mais-de-32-caracteres";
const CRON = "cron-secret-de-teste-c4a";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  ASAAS_API_KEY: "$aact_hmlg_chave-de-teste",
  ASAAS_BASE_URL: `${ASAAS_ORIGIN}/v3`,
  ASAAS_WEBHOOK_TOKEN: TOKEN,
  CRON_SECRET: CRON,
});

const PAYER = { name: "Ana Souza", document: "123.456.789-09", email: "ana@salao.test" };
let pool: Pool;

// ---------------------------------------------------------------- Asaas simulado
type Customer = { id: string; externalReference: string; cpfCnpj: string };
type Subscription = { id: string; customer: string; value: number; nextDueDate: string; billingType: string; externalReference: string };
type Charge = { id: string; customer: string; subscription: string; value: number; dueDate: string };
const asaas = {
  customers: [] as Customer[],
  subscriptions: [] as Subscription[],
  charges: [] as Charge[],
  seq: 0,
  posts: [] as string[],
  bodies: [] as string[],
  /** Próximo POST no caminho: cria e perde a resposta (lose) ou falha antes de criar (fail). */
  fault: new Map<string, "lose" | "fail">(),
  /** Primeira cobrança ainda não gerada / listagem indisponível. */
  chargesDelayed: false,
  listUnavailable: 0,
  /** Busca sem consistência imediata: recursos criados ficam ocultos nas próximas N buscas. */
  searchLag: 0,
  hidden: new Map<string, number>(),
};
function visible(id: string) {
  const left = asaas.hidden.get(id) ?? 0;
  if (left <= 0) return true;
  asaas.hidden.set(id, left - 1);
  return false;
}
const supabaseFaults = { failLink: 0 };

function asaasHandler(url: URL, init?: RequestInit): Response {
  const path = url.pathname.replace(/^\/v3/, "");
  const method = init?.method ?? "GET";
  const list = (data: unknown[]) => Response.json({ object: "list", hasMore: false, totalCount: data.length, limit: 100, offset: 0, data });
  if (method === "POST") {
    asaas.posts.push(path);
    asaas.bodies.push(String(init?.body ?? ""));
    const fault = asaas.fault.get(path);
    asaas.fault.delete(path);
    if (fault === "fail") throw new TypeError("fetch failed (simulado, antes de criar)");
    const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
    let created: unknown;
    if (path === "/customers") {
      const c = { id: `cus_${++asaas.seq}`, externalReference: String(body.externalReference), cpfCnpj: String(body.cpfCnpj) };
      asaas.customers.push(c);
      if (asaas.searchLag > 0) asaas.hidden.set(c.id, asaas.searchLag);
      created = { object: "customer", id: c.id, externalReference: c.externalReference, deleted: false };
    } else if (path === "/subscriptions") {
      const s = {
        id: `sub_${++asaas.seq}`,
        customer: String(body.customer),
        value: Number(body.value),
        nextDueDate: String(body.nextDueDate),
        billingType: String(body.billingType),
        externalReference: String(body.externalReference),
      };
      asaas.subscriptions.push(s);
      if (asaas.searchLag > 0) asaas.hidden.set(s.id, asaas.searchLag);
      asaas.charges.push({ id: `pay_${++asaas.seq}`, customer: s.customer, subscription: s.id, value: s.value, dueDate: s.nextDueDate });
      created = subDto(s);
    } else return new Response("Not found", { status: 404 });
    if (fault === "lose") throw new TypeError("fetch failed (simulado, resposta perdida após criar)");
    return Response.json(created);
  }
  if (path === "/customers") {
    const ref = url.searchParams.get("externalReference");
    return list(asaas.customers.filter((c) => c.externalReference === ref && visible(c.id)).map((c) => ({ id: c.id, externalReference: c.externalReference, deleted: false })));
  }
  if (path === "/subscriptions") {
    const ref = url.searchParams.get("externalReference");
    return list(asaas.subscriptions.filter((s) => s.externalReference === ref && visible(s.id)).map(subDto));
  }
  const m = path.match(/^\/subscriptions\/([^/]+)\/payments$/);
  if (m) {
    if (asaas.listUnavailable > 0) {
      asaas.listUnavailable -= 1;
      return new Response("indisponível", { status: 503 });
    }
    if (asaas.chargesDelayed) return list([]);
    return list(
      asaas.charges
        .filter((c) => c.subscription === m[1])
        .map((c) => ({
          object: "payment", id: c.id, customer: c.customer, subscription: c.subscription, status: "PENDING", value: c.value,
          dueDate: c.dueDate, billingType: "PIX", invoiceUrl: `https://sandbox.asaas.com/i/${c.id}`, deleted: false,
        })),
    );
  }
  return new Response("Not found", { status: 404 });
}
function subDto(s: Subscription) {
  return { object: "subscription", id: s.id, customer: s.customer, status: "ACTIVE", value: s.value, cycle: "MONTHLY",
    billingType: s.billingType, nextDueDate: s.nextDueDate, externalReference: s.externalReference, deleted: false };
}

// ---------------------------------------------------------------- utilitários
async function sql<T extends Record<string, unknown> = Record<string, unknown>>(text: string, values: unknown[] = []) {
  return (await pool.query<T>(text, values)).rows;
}
let n = 0;
async function newBusiness(trialDays = 3) {
  const owner = `00000000-0000-0000-0000-0000c4a${String(++n).padStart(5, "0")}`;
  await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [owner, JSON.stringify({ business_name: `Salão C4a ${n}` })]);
  const [b] = await sql<{ id: string }>("select id from businesses where owner_id = $1", [owner]);
  await sql("update subscriptions set billing_provider = 'stripe', trial_ends_at = now() + make_interval(days => $2) where business_id = $1", [b!.id, trialDays]);
  return b!.id;
}
async function subscribe(businessId: string, plan: "essencial" | "profissional" = "essencial") {
  const { startSubscription } = await import("@/lib/billing/subscribe");
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const { getBillingProvider } = await import("@/lib/billing");
  return startSubscription(createAdminClient(), () => getBillingProvider(), { businessId, plan, method: "pix", payer: PAYER });
}
async function state(businessId: string) {
  const [s] = await sql<{ status: string; plan: string | null; pending_plan: string | null; billing_provider: string; provider_customer_id: string | null; provider_subscription_id: string | null }>(
    "select status, plan, pending_plan, billing_provider, provider_customer_id, provider_subscription_id from subscriptions where business_id = $1",
    [businessId],
  );
  const rows = await sql<{ id: string; status: string; provider_customer_id: string | null; provider_subscription_id: string | null }>(
    "select id::text, status, provider_customer_id, provider_subscription_id from billing_subscriptions where business_id = $1",
    [businessId],
  );
  return { sub: s!, rows };
}
const countPosts = (path: string) => asaas.posts.filter((p) => p === path).length;
const spToday = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("início da assinatura (C4a)", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) {
        if (supabaseFaults.failLink > 0 && url.pathname.endsWith("/rpc/link_billing_subscription")) {
          supabaseFaults.failLink -= 1;
          return Response.json({ code: "08006", message: "conexão perdida (simulada)" }, { status: 503 });
        }
        return fakeSupabase(input, init);
      }
      if (url.origin === ASAAS_ORIGIN) return asaasHandler(url, init);
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;
    // Pendentes deixados por outros arquivos não entram nas reservas do job deste.
    await sql("update webhook_events set attempts = billing_event_max_attempts() where provider = 'asaas' and processed_at is null");
  });

  beforeEach(() => {
    asaas.fault.clear();
    asaas.searchLag = 0;
    asaas.hidden.clear();
    asaas.chargesDelayed = false;
    asaas.listUnavailable = 0;
    supabaseFaults.failLink = 0;
  });

  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("caminho feliz: cliente e assinatura criados, vínculos gravados, link de pagamento; vencimento = fim do trial", async () => {
    const biz = await newBusiness(3);
    const before = asaas.posts.length;
    const res = await subscribe(biz);
    expect(res.status).toBe("checkout");
    if (res.status !== "checkout") return;
    const { sub, rows } = await state(biz);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ id: res.subscriptionRowId, status: "active" });
    expect(sub).toMatchObject({ status: "trialing", plan: null, pending_plan: "essencial", billing_provider: "asaas" });
    expect(sub.provider_customer_id).toBe(rows[0]!.provider_customer_id);
    expect(sub.provider_subscription_id).toBe(rows[0]!.provider_subscription_id);
    const created = asaas.subscriptions.find((s) => s.id === sub.provider_subscription_id)!;
    expect(created).toMatchObject({ externalReference: res.subscriptionRowId, value: 29.9, billingType: "PIX" });
    const [dueRow] = await sql<{ due: string }>(
      "select to_char((trial_ends_at at time zone 'America/Sao_Paulo')::date, 'YYYY-MM-DD') as due from subscriptions where business_id = $1",
      [biz],
    );
    expect(created.nextDueDate).toBe(dueRow!.due);
    expect(res.dueDate).toBe(dueRow!.due);
    expect(res.checkoutUrl).toMatch(/^https:\/\/sandbox\.asaas\.com\/i\/pay_/);
    expect(asaas.posts.slice(before)).toEqual(["/customers", "/subscriptions"]);
    // CPF/CNPJ só vai ao Asaas (normalizado), nunca ao banco
    expect(asaas.customers.at(-1)!.cpfCnpj).toBe("12345678909");
    const leaked = await sql(
      "select 1 from billing_subscriptions b, subscriptions s where s.business_id = $1 and b.business_id = $1 and (row_to_json(b)::text ~ '12345678909|Ana Souza' or row_to_json(s)::text ~ '12345678909|Ana Souza')",
      [biz],
    );
    expect(leaked).toHaveLength(0);
  });

  it("nova chamada depois de concluído: reaproveita tudo, nada é criado de novo", async () => {
    const biz = await newBusiness();
    await subscribe(biz);
    const before = asaas.posts.length;
    const again = await subscribe(biz);
    expect(again.status).toBe("checkout");
    expect(asaas.posts.length).toBe(before);
    expect((await state(biz)).rows).toHaveLength(1);
  });

  it("concorrência: duas execuções simultâneas → uma conclui, a outra recebe in_progress; um cliente e uma assinatura", async () => {
    const biz = await newBusiness();
    const results = await Promise.all([subscribe(biz), subscribe(biz)]);
    expect(results.map((r) => r.status).sort()).toEqual(["checkout", "in_progress"]);
    const { rows, sub } = await state(biz);
    expect(rows).toHaveLength(1);
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1);
    expect(asaas.subscriptions.filter((x) => x.externalReference === rows[0]!.id)).toHaveLength(1);
    expect(sub.provider_subscription_id).toBe(rows[0]!.provider_subscription_id);
    const [lease] = await sql<{ token: string | null }>("select checkout_token::text as token from billing_subscriptions where id = $1", [rows[0]!.id]);
    expect(lease!.token).toBeNull(); // liberada ao fim
    expect((await subscribe(biz)).status).toBe("checkout"); // depois de liberada, nova chamada segue normalmente
  });

  it("concorrência com criação lenta no Asaas: a segunda execução não chama o provedor enquanto a primeira cria", async () => {
    const biz = await newBusiness();
    let releaseCreate!: () => void;
    const gate = new Promise<void>((resolve) => (releaseCreate = resolve));
    const orig = globalThis.fetch;
    let held = false;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (!held && url.origin === ASAAS_ORIGIN && url.pathname === "/v3/subscriptions" && init?.method === "POST") {
        held = true;
        await gate; // primeira execução parada no meio da criação
      }
      return orig(input, init);
    }) as typeof fetch;
    try {
      const first = subscribe(biz);
      while (!held) await new Promise((r) => setTimeout(r, 5));
      const postsBefore = asaas.posts.length;
      expect(await subscribe(biz)).toEqual({ status: "in_progress" });
      expect(asaas.posts.length).toBe(postsBefore); // nenhuma busca/criação concorrente
      releaseCreate();
      expect((await first).status).toBe("checkout");
    } finally {
      globalThis.fetch = orig;
    }
    expect(asaas.subscriptions.filter((x) => x.customer === (asaas.customers.find((c) => c.externalReference === biz)!.id))).toHaveLength(1);
  });

  it("reserva vencida com execução travada: a nova execução assume, encontra pela referência e vincula; a antiga não grava (lost)", async () => {
    const biz = await newBusiness();
    let releaseList!: () => void;
    const gate = new Promise<void>((resolve) => (releaseList = resolve));
    const orig = globalThis.fetch;
    let held = false;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      // primeira execução para logo depois de criar a assinatura no Asaas (antes de gravar o vínculo)
      const res = await orig(input, init);
      if (!held && url.origin === ASAAS_ORIGIN && url.pathname === "/v3/subscriptions" && init?.method === "POST") {
        held = true;
        await gate;
      }
      return res;
    }) as typeof fetch;
    try {
      const stale = subscribe(biz);
      while (!held) await new Promise((r) => setTimeout(r, 5));
      await sql("update billing_subscriptions set checkout_locked_until = now() - interval '1 second' where business_id = $1 and status <> 'ended'", [biz]);
      const fresh = await subscribe(biz); // assume a reserva, encontra a assinatura criada pela referência
      expect(fresh.status).toBe("checkout");
      releaseList();
      expect(await stale).toMatchObject({ status: "retry", step: "link_subscription" }); // token antigo: lost
    } finally {
      globalThis.fetch = orig;
    }
    const { rows, sub } = await state(biz);
    expect(rows).toHaveLength(1);
    expect(asaas.subscriptions.filter((x) => x.externalReference === rows[0]!.id)).toHaveLength(1);
    expect(sub.provider_subscription_id).toBe(rows[0]!.provider_subscription_id);
  });

  it("interrupção: cliente criado e resposta perdida → procura pela referência e segue com o mesmo cliente", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/customers", "lose");
    const res = await subscribe(biz);
    expect(res.status).toBe("checkout");
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1);
  });

  it("cliente: falha de rede sem prova de que não criou → unconfirmed; novas tentativas só consultam; conciliação manual libera", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/customers", "fail"); // o Asaas não recebeu, mas o fluxo não tem como provar
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "customer" });
    const rowId = (await state(biz)).rows[0]!.id;
    const posts = countPosts("/customers");
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "customer" });
    expect(countPosts("/customers")).toBe(posts); // nenhuma segunda criação
    expect(await sql("select clear_checkout_creation($1, 'customer', null, true) as r", [rowId])).toEqual([{ r: "too_recent" }]);
    await sql("update billing_subscriptions set customer_create_started_at = now() - interval '2 hours' where id = $1", [rowId]);
    expect(await sql("select clear_checkout_creation($1, 'customer', null, true) as r", [rowId])).toEqual([{ r: "cleared" }]); // após conferir no Asaas
    expect((await subscribe(biz)).status).toBe("checkout");
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1);
    expect((await state(biz)).rows.map((r) => r.id)).toEqual([rowId]); // mesma linha pending reaproveitada
  });

  it("interrupção: assinatura aceita pelo Asaas e resposta perdida → encontrada pela referência, sem segunda assinatura", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/subscriptions", "lose");
    const res = await subscribe(biz);
    expect(res.status).toBe("checkout");
    if (res.status !== "checkout") return;
    expect(asaas.subscriptions.filter((s) => s.externalReference === res.subscriptionRowId)).toHaveLength(1);
    expect((await state(biz)).sub.provider_subscription_id).toBe(asaas.subscriptions.find((s) => s.externalReference === res.subscriptionRowId)!.id);
  });

  it("assinatura: falha sem prova de que não criou → unconfirmed, sem segunda criação; conciliação manual libera; mesma referência", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/subscriptions", "fail");
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" });
    const { rows, sub } = await state(biz);
    expect(rows[0]).toMatchObject({ status: "pending", provider_subscription_id: null });
    expect(sub.provider_customer_id).not.toBeNull(); // cliente já vinculado antes da assinatura
    const posts = countPosts("/subscriptions");
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" });
    expect(countPosts("/subscriptions")).toBe(posts);
    expect(await sql("select clear_checkout_creation($1, 'subscription') as r", [rows[0]!.id])).toEqual([{ r: "not_confirmed" }]);
    await sql("update billing_subscriptions set subscription_create_started_at = now() - interval '2 hours' where id = $1", [rows[0]!.id]);
    expect(await sql("select clear_checkout_creation($1, 'subscription', null, true) as r", [rows[0]!.id])).toEqual([{ r: "cleared" }]);
    expect(await subscribe(biz)).toMatchObject({ status: "checkout", subscriptionRowId: rows[0]!.id });
    expect(asaas.subscriptions.filter((s) => s.externalReference === rows[0]!.id)).toHaveLength(1);
  });

  it("recusa definitiva do Asaas (HTTP 4xx) na criação: marcador limpo, nova tentativa pode criar", async () => {
    const biz = await newBusiness();
    const orig = globalThis.fetch;
    let refused = false;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (!refused && url.origin === ASAAS_ORIGIN && url.pathname === "/v3/subscriptions" && init?.method === "POST") {
        refused = true;
        return Response.json({ errors: [{ code: "invalid_value" }] }, { status: 400 });
      }
      return orig(input, init);
    }) as typeof fetch;
    try {
      expect(await subscribe(biz)).toMatchObject({ status: "conflict", step: "subscription" });
    } finally {
      globalThis.fetch = orig;
    }
    const [row] = await sql<{ m: Date | null }>("select subscription_create_started_at as m from billing_subscriptions where business_id = $1", [biz]);
    expect(row!.m).toBeNull();
    expect((await subscribe(biz)).status).toBe("checkout");
  });

  it("interrupção: vínculo do cliente ou da assinatura não gravado → nova tentativa reaproveita e vincula", async () => {
    const biz = await newBusiness();
    supabaseFaults.failLink = 1; // 1º vínculo (cliente) falha
    expect(await subscribe(biz)).toMatchObject({ status: "retry", step: "link_customer" });
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1);

    // Agora o vínculo do cliente passa e o da assinatura (2ª chamada) falha, com a assinatura já criada.
    const subsBefore = asaas.subscriptions.length;
    let calls = 0;
    const orig = globalThis.fetch;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.pathname.endsWith("/rpc/link_billing_subscription") && ++calls === 2) {
        return Response.json({ code: "08006", message: "conexão perdida (simulada)" }, { status: 503 });
      }
      return orig(input, init);
    }) as typeof fetch;
    try {
      expect(await subscribe(biz)).toMatchObject({ status: "retry", step: "link_subscription" });
    } finally {
      globalThis.fetch = orig;
    }
    expect(asaas.subscriptions.length).toBe(subsBefore + 1);
    expect((await state(biz)).sub.provider_subscription_id).toBeNull();

    expect((await subscribe(biz)).status).toBe("checkout");
    expect(asaas.subscriptions.length).toBe(subsBefore + 1); // nenhuma segunda assinatura
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1); // nenhum segundo cliente
    expect((await state(biz)).sub.provider_subscription_id).not.toBeNull();
  });

  it("interrupção: primeira cobrança indisponível ou ainda não gerada → retry/awaiting_charge; depois o link, sem recriar", async () => {
    const biz = await newBusiness();
    asaas.listUnavailable = 1;
    expect(await subscribe(biz)).toMatchObject({ status: "retry", step: "first_charge" });
    asaas.chargesDelayed = true;
    const before = asaas.posts.length;
    expect((await subscribe(biz)).status).toBe("awaiting_charge");
    asaas.chargesDelayed = false;
    expect((await subscribe(biz)).status).toBe("checkout");
    expect(asaas.posts.length).toBe(before);
  });

  it("recusas: plano diferente com checkout aberto, pagador inválido, assinatura vigente", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/subscriptions", "fail");
    await subscribe(biz, "essencial");
    expect(await subscribe(biz, "profissional")).toEqual({ status: "refused", reason: "plan_mismatch" });
    const { startSubscription } = await import("@/lib/billing/subscribe");
    const { createAdminClient } = await import("@/lib/supabase/admin");
    const { getBillingProvider } = await import("@/lib/billing");
    const invalid = await startSubscription(createAdminClient(), () => getBillingProvider(), {
      businessId: biz, plan: "essencial", method: "pix", payer: { name: "Ana", document: "123" },
    });
    expect(invalid).toEqual({ status: "refused", reason: "invalid_payer" });
    await sql("update subscriptions set status = 'active', plan = 'essencial' where business_id = $1", [biz]);
    expect(await subscribe(biz)).toMatchObject({ status: "refused", reason: "already_subscribed" });
  });

  it("respostas que não comprovam recusa (429, 400 sem erros do Asaas, 404, 409) preservam o marcador: sem segunda criação", async () => {
    for (const [status, body] of [
      [429, ""],
      [400, "Bad Request"],
      [404, ""],
      [409, JSON.stringify({ errors: [{ code: "conflict" }] })],
    ] as const) {
      const biz = await newBusiness();
      const orig = globalThis.fetch;
      let answered = false;
      globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
        const url = new URL(input instanceof Request ? input.url : String(input));
        if (!answered && url.origin === ASAAS_ORIGIN && url.pathname === "/v3/subscriptions" && init?.method === "POST") {
          answered = true;
          return new Response(body, { status });
        }
        return orig(input, init);
      }) as typeof fetch;
      try {
        expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" });
      } finally {
        globalThis.fetch = orig;
      }
      const [row] = await sql<{ m: Date | null }>("select subscription_create_started_at as m from billing_subscriptions where business_id = $1", [biz]);
      expect(row!.m, `HTTP ${status}`).not.toBeNull();
      const posts = countPosts("/subscriptions");
      expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" });
      expect(countPosts("/subscriptions")).toBe(posts);
    }
  });

  it("recusa de autenticação (401) na criação do cliente limpa o marcador", async () => {
    const biz = await newBusiness();
    const orig = globalThis.fetch;
    let answered = false;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (!answered && url.origin === ASAAS_ORIGIN && url.pathname === "/v3/customers" && init?.method === "POST") {
        answered = true;
        return new Response("", { status: 401 });
      }
      return orig(input, init);
    }) as typeof fetch;
    try {
      expect(await subscribe(biz)).toMatchObject({ status: "conflict", step: "customer" });
    } finally {
      globalThis.fetch = orig;
    }
    const [row] = await sql<{ m: Date | null }>("select customer_create_started_at as m from billing_subscriptions where business_id = $1", [biz]);
    expect(row!.m).toBeNull();
    expect((await subscribe(biz)).status).toBe("checkout");
  });

  it("criação externa ainda em andamento quando o lease vence: B não cria; A conclui sem gravar (lost); C recupera sem duplicar", async () => {
    const biz = await newBusiness();
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    const orig = globalThis.fetch;
    let held = false;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (!held && url.origin === ASAAS_ORIGIN && url.pathname === "/v3/subscriptions" && init?.method === "POST") {
        held = true;
        await gate; // A: requisição de criação ainda em trânsito (o Asaas ainda não processou)
      }
      return orig(input, init);
    }) as typeof fetch;
    try {
      const a = subscribe(biz);
      while (!held) await new Promise((r) => setTimeout(r, 5));
      await sql("update billing_subscriptions set checkout_locked_until = now() - interval '1 second' where business_id = $1 and status <> 'ended'", [biz]);
      const posts = countPosts("/subscriptions");
      expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" }); // B: busca vazia + marcador → não cria
      expect(countPosts("/subscriptions")).toBe(posts);
      release(); // o Asaas processa a criação de A
      expect(await a).toMatchObject({ status: "retry", step: "link_subscription" }); // A perdeu a reserva: não grava
    } finally {
      globalThis.fetch = orig;
    }
    expect((await state(biz)).sub.provider_subscription_id).toBeNull();
    expect(await subscribe(biz)).toMatchObject({ status: "checkout" }); // C: encontra pela referência e vincula
    const { rows, sub } = await state(biz);
    expect(asaas.subscriptions.filter((s) => s.externalReference === rows[0]!.id)).toHaveLength(1);
    expect(sub.provider_subscription_id).toBe(asaas.subscriptions.find((s) => s.externalReference === rows[0]!.id)!.id);
  });

  it("resposta perdida após aceitar + busca temporariamente vazia (assinatura): unconfirmed sem nova criação até aparecer; depois vincula", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/subscriptions", "lose");
    asaas.searchLag = 2; // a assinatura criada some das 2 próximas buscas
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" }); // busca pós-incerteza vazia
    const posts = countPosts("/subscriptions");
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "subscription" }); // ainda vazia: só consulta
    expect(countPosts("/subscriptions")).toBe(posts);
    expect((await subscribe(biz)).status).toBe("checkout"); // apareceu na busca: vincula
    const { rows } = await state(biz);
    expect(asaas.subscriptions.filter((s) => s.externalReference === rows[0]!.id)).toHaveLength(1);
    const [m] = await sql<{ m: Date | null }>("select subscription_create_started_at as m from billing_subscriptions where id = $1", [rows[0]!.id]);
    expect(m!.m).toBeNull(); // marcador limpo pelo vínculo
  });

  it("resposta perdida após aceitar + busca temporariamente vazia (cliente): sem segundo cliente; recupera depois", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/customers", "lose");
    asaas.searchLag = 2;
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "customer" });
    expect(await subscribe(biz)).toMatchObject({ status: "unconfirmed", step: "customer" });
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1);
    expect((await subscribe(biz)).status).toBe("checkout");
    expect(asaas.customers.filter((c) => c.externalReference === biz)).toHaveLength(1);
    expect((await state(biz)).sub.provider_customer_id).toBe(asaas.customers.find((c) => c.externalReference === biz)!.id);
  });

  it("conciliação manual não é permitida com reserva vigente", async () => {
    const biz = await newBusiness();
    asaas.fault.set("/subscriptions", "fail");
    await subscribe(biz);
    const rowId = (await state(biz)).rows[0]!.id;
    await sql("update billing_subscriptions set checkout_token = gen_random_uuid(), checkout_locked_until = now() + interval '1 minute' where id = $1", [rowId]);
    expect(await sql("select clear_checkout_creation($1, 'subscription') as r", [rowId])).toEqual([{ r: "locked" }]);
  });

  it("C3 compatível: webhook antes do vínculo fica pendente; depois do vínculo o job aplica; ativa e concede uma vez; trial não acumula", async () => {
    const biz = await newBusiness(3);
    // Cobrança paga antes de o vínculo da assinatura ser gravado (resposta do Asaas perdida)
    asaas.fault.set("/subscriptions", "fail");
    await subscribe(biz);
    const { rows } = await state(biz);
    // simula: o Asaas criou a assinatura (pedido anterior) e o cliente pagou antes do nosso vínculo
    const customer = (await state(biz)).sub.provider_customer_id!;
    asaas.subscriptions.push({ id: "sub_C3", customer, value: 29.9, nextDueDate: spToday(), billingType: "PIX", externalReference: rows[0]!.id });
    asaas.charges.push(
      { id: "pay_C3a", customer, subscription: "sub_C3", value: 29.9, dueDate: spToday() },
      { id: "pay_C3b", customer, subscription: "sub_C3", value: 29.9, dueDate: (() => { const d = new Date(`${spToday()}T12:00:00Z`); d.setUTCMonth(d.getUTCMonth() + 1); return d.toISOString().slice(0, 10); })() },
    );
    const { POST } = await import("@/app/api/webhooks/asaas/route");
    const hook = await POST(new NextRequest("https://app.avalia.test/api/webhooks/asaas", {
      method: "POST",
      headers: { "content-type": "application/json", "asaas-access-token": TOKEN },
      body: JSON.stringify({ id: "evt_C4A_1", event: "PAYMENT_RECEIVED", dateCreated: "2026-12-05 10:00:00",
        payment: { object: "payment", id: "pay_C3a", customer, subscription: "sub_C3", value: 29.9, billingType: "PIX", status: "RECEIVED", dueDate: spToday(), originalDueDate: spToday() } }),
    }));
    expect(await hook.json()).toMatchObject({ received: true, processed: false });

    // nova tentativa do checkout: encontra a assinatura pela referência e grava o vínculo
    const res = await subscribe(biz);
    expect(res.status).toBe("checkout");
    expect((await state(biz)).sub.provider_subscription_id).toBe("sub_C3");

    const { POST: job } = await import("@/app/api/jobs/billing-events/route");
    await job(new NextRequest("https://app.avalia.test/api/jobs/billing-events", { method: "POST", headers: { authorization: `Bearer ${CRON}` } }));
    const [ev] = await sql<{ result: string }>("select result from webhook_events where provider = 'asaas' and external_id = 'evt_C4A_1'");
    expect(ev!.result).toBe("applied");
    expect((await state(biz)).sub).toMatchObject({ status: "active", plan: "essencial", pending_plan: null });
    const [grants] = await sql<{ n: number }>("select count(*)::int as n from credit_grants where business_id = $1 and source = 'plan_cycle'", [biz]);
    expect(grants!.n).toBe(1);
    const [avail] = await sql<{ n: number }>("select available_credits($1) as n", [biz]);
    expect(avail!.n).toBe(20); // franquia começou hoje: os 10 do trial não acumulam
  });
});
