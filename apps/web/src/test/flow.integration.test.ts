// Fluxo completo do critério de aceite, com o código real do app:
// conectar Z-API (token inválido → erro → retry) → cadastrar cliente → cron dispara → status → clique,
// mais opt-out "SAIR", limite mensal e token revogado durante o envio.
//
// Banco: Postgres 16 real com as migrações (scripts/test-integration.sh).
// API REST do Supabase: tradutor mínimo em src/test/fake-postgrest.ts (sem Docker).
// Z-API: simulada em memória neste arquivo.

import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { NextRequest } from "next/server";
import { Pool } from "pg";
import { createFakePostgrest } from "./fake-postgrest";

const DATABASE_URL = process.env.DATABASE_URL;
const SUPABASE_URL = "http://supabase.test";
const ZAPI_URL = "http://zapi.test";

Object.assign(process.env, {
  NEXT_PUBLIC_SUPABASE_URL: SUPABASE_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  ZAPI_BASE_URL: ZAPI_URL,
  ZAPI_CLIENT_TOKEN: "client-token-teste",
  ZAPI_WEBHOOK_SECRET: "whsec-teste",
  CRON_SECRET: "cron-teste",
  NEXT_PUBLIC_APP_URL: "https://app.avalia.test",
  NEXT_PUBLIC_SHORT_LINK_BASE: "https://avalia.test",
  CLICK_IP_HASH_SALT: "sal-teste",
});

// ---------------------------------------------------------------------------
// Z-API simulada
// ---------------------------------------------------------------------------
const zapi = {
  instanceId: "3C0FFEE1234567890ABC",
  token: "TOKEN-VALIDO-123",
  connected: false,
  sent: [] as { phone: string; message: string; messageId: string }[],
  webhookUrl: null as string | null,
  requests: 0,
  /** Próximas respostas HTTP de erro do send-text (ex.: 429 recusa confirmada, 502 resultado incerto). */
  failSend: [] as number[],
};

// Simula falha do banco ao gravar o resultado de um envio já feito (PATCH status=sent).
const dbFaults = { failSentPersist: 0, failOptOut: 0, failDeliveredPersist: 0 };

function zapiFetch(url: URL, init: RequestInit | undefined): Response {
  zapi.requests += 1;
  const clientToken = (init?.headers as Record<string, string> | undefined)?.["Client-Token"];
  if (clientToken !== "client-token-teste") {
    return Response.json({ error: "your client-token is not configured" }, { status: 400 });
  }
  const match = /^\/instances\/([^/]+)\/token\/([^/]+)\/(.+)$/.exec(url.pathname);
  if (!match) return new Response("not found", { status: 404 });
  const [, instanceId, token, endpoint] = match;
  if (instanceId !== zapi.instanceId || token !== zapi.token) {
    return Response.json({ error: "Instance not found" }, { status: 404 });
  }
  switch (endpoint) {
    case "status":
      return Response.json(
        zapi.connected
          ? { connected: true, error: "You are already connected", smartphoneConnected: true }
          : { connected: false, error: "You are not connected", smartphoneConnected: false },
      );
    case "qr-code/image":
      return Response.json({ value: "data:image/png;base64,QRFAKE" });
    case "update-every-webhooks":
      zapi.webhookUrl = (JSON.parse(String(init?.body)) as { value: string }).value;
      return Response.json({ value: true });
    case "send-text": {
      if (!zapi.connected) return Response.json({ error: "You are not connected" }, { status: 400 });
      const failStatus = zapi.failSend.shift();
      if (failStatus) return new Response("falha simulada", { status: failStatus });
      const body = JSON.parse(String(init?.body)) as { phone: string; message: string };
      const messageId = `WAMSG${zapi.sent.length + 1}`;
      zapi.sent.push({ ...body, messageId });
      return Response.json({ zaapId: `Z${messageId}`, messageId, id: messageId });
    }
    default:
      return new Response("not found", { status: 404 });
  }
}

// ---------------------------------------------------------------------------
// Infra
// ---------------------------------------------------------------------------
let pool: Pool;
let businessId = "";
const OWNER = "00000000-0000-0000-0000-00000000f10a";

async function sql<T extends Record<string, unknown> = Record<string, unknown>>(text: string, values: unknown[] = []) {
  return (await pool.query<T>(text, values)).rows;
}

/** Executa SQL como o usuário logado (papel authenticated + sub do JWT), como o app faria pelo navegador. */
async function asOwner(text: string, values: unknown[] = []) {
  const client = await pool.connect();
  try {
    await client.query("begin");
    await client.query("set local role authenticated");
    await client.query(`set local request.jwt.claim.sub = '${OWNER}'`);
    const res = await client.query(text, values);
    await client.query("commit");
    return res.rows;
  } catch (error) {
    await client.query("rollback");
    throw error;
  } finally {
    client.release();
  }
}

async function message(phone: string) {
  const rows = await sql<{
    id: string;
    status: string;
    token: string;
    failed_reason: string | null;
    provider_message_id: string | null;
    delivered_at: Date | null;
    read_at: Date | null;
    click_count: number;
    first_clicked_at: Date | null;
  }>(
    `select m.* from messages m join customers c on c.id = m.customer_id
      where c.phone_e164 = $1 order by m.created_at desc limit 1`,
    [phone],
  );
  const row = rows[0];
  if (!row) throw new Error(`sem mensagem para ${phone}`);
  return row;
}

async function connection() {
  const rows = await sql<{ status: string; last_error: string | null; phone_e164: string | null; webhooks_registered_at: Date | null }>(
    "select * from whatsapp_connections where business_id = $1",
    [businessId],
  );
  return rows[0];
}

async function register(name: string, phone: string, consent: boolean) {
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const { registerAppointments } = await import("@/lib/appointments");
  const [business] = await sql("select * from businesses where id = $1", [businessId]);
  const toIso = (v: unknown) => (v instanceof Date ? v.toISOString() : v);
  const row = Object.fromEntries(Object.entries(business ?? {}).map(([k, v]) => [k, toIso(v)]));
  return registerAppointments(
    createAdminClient(),
    row as never,
    [{ name, phone, servedAt: new Date(Date.now() - 3 * 3_600_000), consentSource: consent ? "manual" : null }],
    "manual",
  );
}

async function runCron(secret = "cron-teste") {
  const { GET } = await import("@/app/api/jobs/send/route");
  const res = await GET(new NextRequest("https://app.avalia.test/api/jobs/send", { headers: { authorization: `Bearer ${secret}` } }));
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}

async function webhook(payload: unknown, secret = "whsec-teste") {
  const { POST } = await import("@/app/api/webhooks/zapi/route");
  const res = await POST(
    new NextRequest(`https://app.avalia.test/api/webhooks/zapi?secret=${secret}`, {
      method: "POST",
      body: JSON.stringify(payload),
      headers: { "content-type": "application/json" },
    }),
  );
  return { status: res.status, body: (await res.json()) as Record<string, unknown> };
}

async function webhookRaw(body: string, secret = "whsec-teste") {
  const { POST } = await import("@/app/api/webhooks/zapi/route");
  const res = await POST(
    new NextRequest(`https://app.avalia.test/api/webhooks/zapi?secret=${secret}`, {
      method: "POST",
      body,
      headers: { "content-type": "application/json" },
    }),
  );
  return res.status;
}

async function loggedEvent(externalId: string) {
  const rows = await sql<{ event_type: string; payload_text: string; processed_at: Date | null; error: string | null }>(
    "select event_type, payload::text as payload_text, processed_at, error from webhook_events where provider = 'zapi' and external_id = $1",
    [externalId],
  );
  return rows[0];
}

async function sync(withQr: boolean) {
  const { createAdminClient } = await import("@/lib/supabase/admin");
  const { syncConnection } = await import("@/lib/whatsapp/service");
  return syncConnection(createAdminClient(), businessId, { withQr });
}

const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("fluxo de ponta a ponta: conectar → cadastrar → cron → clique", () => {
  const realFetch = globalThis.fetch;

  beforeAll(async () => {
    pool = new Pool({ connectionString: DATABASE_URL });
    const fakeSupabase = createFakePostgrest(pool, { role: "service_role" });
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      if (url.origin === SUPABASE_URL) {
        const body = typeof init?.body === "string" ? init.body : "";
        if (dbFaults.failSentPersist > 0 && init?.method === "PATCH" && url.pathname.endsWith("/messages") && body.includes('"status":"sent"')) {
          dbFaults.failSentPersist -= 1;
          return Response.json({ code: "08006", message: "conexão com o banco perdida (simulada)" }, { status: 503 });
        }
        if (dbFaults.failDeliveredPersist > 0 && init?.method === "PATCH" && url.pathname.endsWith("/messages") && body.includes('"delivered_at"')) {
          dbFaults.failDeliveredPersist -= 1;
          return Response.json({ code: "08006", message: "conexão com o banco perdida (simulada)" }, { status: 503 });
        }
        if (dbFaults.failOptOut > 0 && url.pathname.endsWith("/rpc/register_opt_out")) {
          dbFaults.failOptOut -= 1;
          return Response.json({ code: "08006", message: "conexão com o banco perdida (simulada)" }, { status: 503 });
        }
        return fakeSupabase(input, init);
      }
      if (url.origin === ZAPI_URL) return zapiFetch(url, init);
      throw new Error(`fetch inesperado no teste: ${url}`);
    }) as typeof fetch;

    // Cadastro: o trigger cria o negócio e o trial.
    await sql("insert into auth.users (id, raw_user_meta_data) values ($1, $2)", [
      OWNER,
      JSON.stringify({ business_name: "Salão da Ana", owner_whatsapp: "+5521999990000" }),
    ]);
    // Onboarding concluído, feito como o usuário (RLS + permissões de coluna).
    await asOwner(
      `update businesses set segment = 'salao', phone_e164 = '+5521988887777',
         review_url = 'https://search.google.com/local/writereview?placeid=ChIJtesteAvalia1',
         send_window_start = '00:00', send_window_end = '23:59', send_weekdays = '{0,1,2,3,4,5,6}',
         onboarding_step = 4, onboarding_completed_at = now()`,
    );
    const [business] = await asOwner("select id from businesses");
    businessId = String(business?.id);
    await asOwner(
      `insert into templates (business_id, segment, name, body, is_active)
       values ($1, 'salao', 'Minha mensagem', 'Oi, {nome_cliente}! Aqui é do {nome_negocio}. Avalie: {link_avaliacao}', true)`,
      [businessId],
    );
  });

  afterAll(async () => {
    globalThis.fetch = realFetch;
    await pool?.end();
  });

  it("signup criou negócio e trial de 7 dias", async () => {
    const [sub] = await sql<{ status: string; days: number }>(
      "select status, round(extract(epoch from trial_ends_at - now()) / 86400)::int as days from subscriptions where business_id = $1",
      [businessId],
    );
    expect(sub).toEqual({ status: "trialing", days: 7 });
  });

  it("token inválido leva a conexão para 'error' com motivo", async () => {
    await asOwner("select connect_whatsapp($1, $2)", [zapi.instanceId, "TOKEN-ERRADO-999"]);
    const view = await sync(true);
    expect(view.status).toBe("error");
    expect(view.lastError).toMatch(/inválidos/);
    expect(view.qr ?? null).toBeNull();
  });

  it("corrigir o token e reconectar volta para 'pending_qr' com QR e registra o webhook", async () => {
    await asOwner("select connect_whatsapp($1, $2)", [zapi.instanceId, zapi.token]);
    const view = await sync(true);
    expect(view.status).toBe("pending_qr");
    expect(view.lastError).toBeNull();
    expect(view.qr).toBe("data:image/png;base64,QRFAKE");
    expect(zapi.webhookUrl).toBe("https://app.avalia.test/api/webhooks/zapi?secret=whsec-teste");
  });

  it("webhook de conexão leva para 'connected'", async () => {
    zapi.connected = true;
    const res = await webhook({ type: "ConnectedCallback", instanceId: zapi.instanceId, connected: true, phone: "5521988887777", momment: 1 });
    expect(res).toEqual({ status: 200, body: { ok: true, matched: true } });
    expect(await connection()).toMatchObject({ status: "connected", last_error: null, phone_e164: "+5521988887777" });
  });

  it("cadastra clientes: com consentimento agenda, sem consentimento não envia", async () => {
    expect(await register("ana maria", "+5521999991234", true)).toEqual({ scheduled: 1, skipped: 0 });
    expect(await register("Bruno", "+5521999995678", false)).toEqual({ scheduled: 0, skipped: 1 });
    expect((await message("+5521999995678")).status).toBe("skipped_no_consent");
  });

  it("cron com segredo errado é recusado", async () => {
    expect((await runCron("errado")).status).toBe(401);
  });

  it("cron dispara pela Z-API com template, link curto e rodapé", async () => {
    const res = await runCron();
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ ok: true, claimed: 1, sent: 1 });

    const ana = await message("+5521999991234");
    expect(ana.status).toBe("sent");
    expect(ana.provider_message_id).toBe("WAMSG1");
    expect(zapi.sent[0]).toEqual({
      phone: "5521999991234",
      message: `Oi, Ana! Aqui é do Salão da Ana. Avalie: https://avalia.test/r/${ana.token}\n\nPara não receber mais mensagens, responda SAIR.`,
      messageId: "WAMSG1",
    });
    expect((await runCron()).body).toMatchObject({ claimed: 0 }); // nada repetido
  });

  it("webhook de status marca entregue e lido", async () => {
    await webhook({ type: "MessageStatusCallback", instanceId: zapi.instanceId, status: "READ", ids: ["WAMSG1"], momment: 2 });
    expect((await message("+5521999991234")).delivered_at).not.toBeNull();
  });

  it("clique registra e redireciona para o Google com UTM; pré-visualização do WhatsApp não conta", async () => {
    const { GET } = await import("@/app/r/[token]/route");
    const ana = await message("+5521999991234");
    const click = (ua: string) =>
      GET(new NextRequest(`https://avalia.test/r/${ana.token}`, { headers: { "user-agent": ua, "x-forwarded-for": "200.1.2.3" } }), {
        params: { token: ana.token },
      });

    const preview = await click("WhatsApp/2.23.20.0 A");
    expect(preview.status).toBe(302);
    expect((await message("+5521999991234")).click_count).toBe(0);

    const human = await click("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)");
    expect(human.status).toBe(302);
    const location = new URL(human.headers.get("location") ?? "");
    expect(location.origin + location.pathname).toBe("https://search.google.com/local/writereview");
    expect(location.searchParams.get("placeid")).toBe("ChIJtesteAvalia1");
    expect(location.searchParams.get("utm_source")).toBe("whatsapp");
    const after = await message("+5521999991234");
    expect(after.click_count).toBe(1);
    expect(after.first_clicked_at).not.toBeNull();

    const [events] = await sql<{ n: number; hashed: number }>(
      "select count(*)::int as n, count(*) filter (where ip_hash ~ '^[a-f0-9]{64}$')::int as hashed from click_events",
    );
    expect(events).toEqual({ n: 2, hashed: 2 });

    const missing = await GET(new NextRequest("https://avalia.test/r/zzzzzzzz"), { params: { token: "zzzzzzzz" } });
    expect(missing.status).toBe(404);
  });

  it("cliente responde SAIR: opt-out cancela o pendente e nada é enviado", async () => {
    await register("Carla", "+5521977776666", true);
    const payload = {
      type: "ReceivedCallback",
      instanceId: zapi.instanceId,
      messageId: "IN-1",
      phone: "5521977776666",
      fromMe: false,
      isGroup: false,
      momment: 3,
      text: { message: "Sair" },
    };
    expect((await webhook(payload)).body).toEqual({ ok: true, matched: true });
    expect((await webhook(payload)).body).toEqual({ duplicate: true }); // idempotente
    expect((await message("+5521977776666")).status).toBe("skipped_opt_out");
    const sentBefore = zapi.sent.length;
    await runCron();
    expect(zapi.sent.length).toBe(sentBefore);
  });

  it("reimportação de quem pediu SAIR: nada é agendado (E10, RN-12)", async () => {
    // Sem a checagem de opt-out na criação, a reimportação contava o telefone como
    // "agendado" e a mensagem só era descartada depois, no worker.
    const result = await register("Carla", "+5521977776666", true);
    expect(result).toEqual({ scheduled: 0, skipped: 1 });
    expect((await message("+5521977776666")).status).toBe("skipped_opt_out");
    const sentBefore = zapi.sent.length;
    await runCron();
    expect(zapi.sent.length).toBe(sentBefore);
  });

  it("privacidade: o SAIR fica registrado só com metadados, sem texto nem telefone", async () => {
    const logged = await loggedEvent("received:IN-1");
    expect(logged?.event_type).toBe("ReceivedCallback");
    expect(logged?.processed_at).not.toBeNull();
    expect(JSON.parse(logged?.payload_text ?? "{}")).toEqual({
      instanceId: zapi.instanceId,
      messageId: "IN-1",
      command: "opt_out",
      momment: 3,
    });
    expect(logged?.payload_text).not.toMatch(/sair/i);
    expect(logged?.payload_text).not.toContain("977776666");
  });

  it("privacidade: conversa comum é ignorada e não deixa nenhum registro", async () => {
    const before = await sql<{ n: number }>("select count(*)::int as n from webhook_events");
    const res = await webhook({
      type: "ReceivedCallback",
      instanceId: zapi.instanceId,
      messageId: "IN-CONVERSA",
      phone: "5521977776666",
      fromMe: false,
      isGroup: false,
      momment: 4,
      text: { message: "Oi! Posso remarcar para sexta? Meu endereço mudou." },
    });
    expect(res).toEqual({ status: 200, body: { ignored: true } });
    const after = await sql<{ n: number }>("select count(*)::int as n from webhook_events");
    expect(after[0]?.n).toBe(before[0]?.n);
    const leaked = await sql<{ n: number }>(
      "select count(*)::int as n from webhook_events where payload::text ilike '%remarcar%' or payload::text like '%977776666%'",
    );
    expect(leaked[0]?.n).toBe(0);
  });

  it("status de entrega: registro guarda só ids e status, e reentrega é idempotente", async () => {
    const payload = { type: "MessageStatusCallback", instanceId: zapi.instanceId, status: "READ", ids: ["WAMSG1"], momment: 2, phone: "5521999991234" };
    const { webhookEventKey, zapiWebhookSchema } = await import("@/lib/whatsapp/webhook");
    const logged = await loggedEvent(webhookEventKey(zapiWebhookSchema.parse(payload)));
    expect(logged?.processed_at).not.toBeNull();
    expect(JSON.parse(logged?.payload_text ?? "{}")).toEqual({ instanceId: zapi.instanceId, status: "READ", ids: ["WAMSG1"], momment: 2 });
    expect(logged?.payload_text).not.toContain("999991234");
    expect((await webhook(payload)).body).toEqual({ duplicate: true });
    expect((await message("+5521999991234")).read_at).not.toBeNull();
  });

  it("falha ao gravar o status: responde 500, evento fica pendente e a reentrega recupera", async () => {
    await sql("update messages set delivered_at = null where provider_message_id = 'WAMSG1'");
    const payload = { type: "MessageStatusCallback", instanceId: zapi.instanceId, status: "RECEIVED", ids: ["WAMSG1"], momment: 7 };
    const { webhookEventKey, zapiWebhookSchema } = await import("@/lib/whatsapp/webhook");
    const key = webhookEventKey(zapiWebhookSchema.parse(payload));

    dbFaults.failDeliveredPersist = 1;
    expect((await webhook(payload)).status).toBe(500);
    const failed = await loggedEvent(key);
    expect(failed?.processed_at).toBeNull();
    expect(failed?.error).toMatch(/update delivered_at falhou/);
    expect((await message("+5521999991234")).delivered_at).toBeNull();

    expect(await webhook(payload)).toEqual({ status: 200, body: { ok: true, matched: true } });
    const done = await loggedEvent(key);
    expect(done?.processed_at).not.toBeNull();
    expect(done?.error).toBeNull();
    expect((await message("+5521999991234")).delivered_at).not.toBeNull();
  });

  it("webhook inválido continua recusado (JSON quebrado, segredo errado) e formato desconhecido não é gravado", async () => {
    const before = await sql<{ n: number }>("select count(*)::int as n from webhook_events");
    expect(await webhookRaw("{nao é json")).toBe(400);
    expect(await webhook({ type: "ReceivedCallback", phone: "5521977776666" })).toEqual({ status: 200, body: { ignored: true } });
    const after = await sql<{ n: number }>("select count(*)::int as n from webhook_events");
    expect(after[0]?.n).toBe(before[0]?.n);
    expect(await webhookRaw(JSON.stringify({ type: "ConnectedCallback", instanceId: zapi.instanceId }), "errado")).toBe(401);
  });

  it("falha ao registrar o opt-out: a reentrega da Z-API reprocessa e o SAIR não se perde", async () => {
    await register("Hugo", "+5521921112222", true);
    const payload = {
      type: "ReceivedCallback",
      instanceId: zapi.instanceId,
      messageId: "IN-FALHA",
      phone: "5521921112222",
      fromMe: false,
      isGroup: false,
      momment: 5,
      text: { message: "PARAR" },
    };
    dbFaults.failOptOut = 1;
    const first = await webhook(payload);
    expect(first.status).toBe(500);
    const failed = await loggedEvent("received:IN-FALHA");
    expect(failed?.processed_at).toBeNull();
    expect(failed?.error).toMatch(/register_opt_out falhou/);
    expect(failed?.error).not.toContain("921112222");
    expect((await message("+5521921112222")).status).not.toBe("skipped_opt_out");

    const retry = await webhook(payload);
    expect(retry).toEqual({ status: 200, body: { ok: true, matched: true } });
    const done = await loggedEvent("received:IN-FALHA");
    expect(done?.processed_at).not.toBeNull();
    expect(done?.error).toBeNull();
    expect((await message("+5521921112222")).status).toBe("skipped_opt_out");
    const [optOut] = await sql<{ n: number }>("select count(*)::int as n from opt_outs where phone_e164 = '+5521921112222'");
    expect(optOut?.n).toBe(1);
    expect((await webhook(payload)).body).toEqual({ duplicate: true });
  });

  it("webhook com segredo errado é recusado", async () => {
    expect((await webhook({ type: "ConnectedCallback", instanceId: zapi.instanceId }, "errado")).status).toBe(401);
  });

  it("limite mensal bloqueia com erro claro", async () => {
    await sql("update businesses set monthly_send_limit = 1 where id = $1", [businessId]);
    await register("Dani", "+5521966665555", true);
    const res = await runCron();
    expect(res.body).toMatchObject({ skipped: 1, sent: 0 });
    const dani = await message("+5521966665555");
    expect(dani.status).toBe("skipped_quota");
    expect(dani.failed_reason).toBe("Limite de 1 envios do mês atingido. Os envios voltam no dia 1º.");
    await sql("update businesses set monthly_send_limit = 500 where id = $1", [businessId]);
  });

  it("token revogado durante o envio: conexão vai para 'error' e a mensagem espera, sem gastar tentativa", async () => {
    zapi.token = "TOKEN-ROTACIONADO";
    await register("Edu", "+5521955554444", true);
    const res = await runCron();
    expect(res.body).toMatchObject({ held: 1 });
    const edu = await message("+5521955554444");
    expect(edu.status).toBe("waiting_connection");
    expect(await connection()).toMatchObject({ status: "error" });
    expect((await connection())?.last_error).toMatch(/recusou o ID ou o token/);

    // Com a conexão em erro, a próxima rodada nem chama a Z-API.
    await sql("update messages set scheduled_for = now() - interval '1 minute' where id = $1", [edu.id]);
    const sentBefore = zapi.sent.length;
    expect((await runCron()).body).toMatchObject({ held: 1 });
    expect(zapi.sent.length).toBe(sentBefore);
  });

  it("dono salva o token novo e reconecta: a mensagem que esperava sai", async () => {
    await asOwner("select connect_whatsapp($1, $2)", [zapi.instanceId, zapi.token]);
    expect((await sync(true)).status).toBe("connected"); // a instância continua conectada na Z-API
    const edu = await message("+5521955554444");
    await sql("update messages set scheduled_for = now() - interval '1 minute' where id = $1", [edu.id]);
    expect((await runCron()).body).toMatchObject({ sent: 1 });
    expect((await message("+5521955554444")).status).toBe("sent");
  });

  it("mesmo cliente em menos de 30 dias não recebe de novo", async () => {
    await register("Ana Maria", "+5521999991234", true);
    expect((await runCron()).body).toMatchObject({ skipped: 1, sent: 0 });
    expect((await message("+5521999991234")).status).toBe("skipped_duplicate");
  });

  it("disparo manual de quem falhou respeita as mesmas regras", async () => {
    const { createAdminClient } = await import("@/lib/supabase/admin");
    const { processClaimedMessage } = await import("@/lib/sending/worker");
    const dani = await message("+5521966665555");
    const admin = createAdminClient();
    const { data } = await admin.rpc("claim_message", { p_message_id: dani.id, p_business_id: businessId });
    const claimed = data?.[0];
    expect(claimed?.status).toBe("sending");
    const outcome = await processClaimedMessage(admin, claimed!, { manual: true });
    expect(outcome.result).toBe("sent");
    expect((await message("+5521966665555")).status).toBe("sent");
  });
  it("falha ao gravar o resultado depois de enviar: nunca reenvia", async () => {
    await register("Fabi", "+5521944443333", true);
    dbFaults.failSentPersist = 3; // todas as tentativas de gravar 'sent' falham
    const before = zapi.sent.length;
    const res = await runCron();
    expect(res.body).toMatchObject({ claimed: 1, sent: 1 });
    expect(zapi.sent.length).toBe(before + 1);
    expect((await message("+5521944443333")).status).toBe("sending"); // não foi reagendada

    expect((await runCron()).body).toMatchObject({ claimed: 0 }); // não é reservada de novo
    await sql("update messages set claimed_at = now() - interval '11 minutes' where status = 'sending'");
    await runCron();
    const fabi = await message("+5521944443333");
    expect(fabi.status).toBe("send_uncertain"); // presa em 'sending': pode ter sido entregue
    expect(fabi.failed_reason).toMatch(/Envio interrompido/);
    expect(zapi.sent.length).toBe(before + 1); // continua um único envio
  });

  it("falha momentânea ao gravar: grava na nova tentativa, com um único envio", async () => {
    await register("Gabi", "+5521933332222", true);
    dbFaults.failSentPersist = 1;
    const before = zapi.sent.length;
    expect((await runCron()).body).toMatchObject({ sent: 1 });
    expect(zapi.sent.length).toBe(before + 1);
    expect((await message("+5521933332222")).status).toBe("sent");
  });

  it("sem ZAPI_CLIENT_TOKEN: não chama a Z-API e explica o motivo sem mudar o estado da conexão", async () => {
    const saved = process.env.ZAPI_CLIENT_TOKEN;
    delete process.env.ZAPI_CLIENT_TOKEN;
    try {
      const requestsBefore = zapi.requests;
      const view = await sync(true);
      expect(view.status).toBe("connected");
      expect(view.lastError).toBe("Configuração do servidor incompleta: defina ZAPI_CLIENT_TOKEN.");
      expect(zapi.requests).toBe(requestsBefore);
      expect((await connection())?.status).toBe("connected");
    } finally {
      process.env.ZAPI_CLIENT_TOKEN = saved;
    }
  });

  // ---------------------------------------------------------------- créditos (RN-19)
  async function openConsumes(phone: string) {
    const msg = await message(phone);
    const [row] = await sql<{ open: number; consumes: number; refunds: number }>(
      `select coalesce(-sum(amount), 0)::int as open,
              count(*) filter (where entry_type = 'consume')::int as consumes,
              count(*) filter (where entry_type = 'refund')::int as refunds
         from credit_ledger where message_id = $1`,
      [msg.id],
    );
    return row!;
  }
  async function available() {
    const [row] = await sql<{ n: number }>("select available_credits($1) as n", [businessId]);
    return row!.n;
  }

  it("créditos: todo envio aceito consome exatamente 1 crédito do trial", async () => {
    const [check] = await sql<{ sent: number; bad: number; trial_left: number }>(
      `select count(*) filter (where m.status = 'sent')::int as sent,
              count(*) filter (where m.status = 'sent' and coalesce(o.open, 0) <> 1)::int as bad,
              (select remaining from credit_grants where business_id = $1 and source = 'trial') as trial_left
         from messages m
         left join (select message_id, -sum(amount) as open from credit_ledger
                     where entry_type in ('consume', 'refund') group by message_id) o on o.message_id = m.id
        where m.business_id = $1 and not m.is_test`,
      [businessId],
    );
    expect(check!.sent).toBeGreaterThan(0);
    expect(check!.bad).toBe(0);
    expect(await available()).toBe(check!.trial_left);
    // Fabi: enviada mas sem gravar o resultado (virou 'failed'): o crédito continua consumido
    expect((await openConsumes("+5521944443333")).open).toBe(1);
  });

  it("créditos: recusa confirmada da Z-API devolve o crédito; a nova tentativa consome de novo", async () => {
    await register("Ivo", "+5521922221111", true);
    const before = await available();
    zapi.failSend.push(429);
    expect((await runCron()).body).toMatchObject({ sent: 0 });
    const ivo = await message("+5521922221111");
    expect(ivo.status).toBe("scheduled"); // nova tentativa agendada
    expect(await openConsumes("+5521922221111")).toEqual({ open: 0, consumes: 1, refunds: 1 });
    expect(await available()).toBe(before);

    await sql("update messages set scheduled_for = now() - interval '1 minute' where id = $1", [ivo.id]);
    expect((await runCron()).body).toMatchObject({ sent: 1 });
    expect(await openConsumes("+5521922221111")).toEqual({ open: 1, consumes: 2, refunds: 1 });
    expect(await available()).toBe(before - 1);
  });

  it("envio incerto: vira send_uncertain, sem reenvio nem devolução; bloqueia novo pedido em 30 dias; reenvio só confirmado", async () => {
    await register("Joana", "+5521922223333", true);
    const before = await available();
    const sentBefore = zapi.sent.length;
    zapi.failSend.push(502);
    expect((await runCron()).body).toMatchObject({ uncertain: 1, sent: 0 });
    const joana = await message("+5521922223333");
    expect(joana.status).toBe("send_uncertain");
    expect(joana.failed_reason).toMatch(/incerto/);
    expect(await openConsumes("+5521922223333")).toEqual({ open: 1, consumes: 1, refunds: 0 });
    expect(await available()).toBe(before - 1);

    // cron nunca pega a mensagem incerta, mesmo vencida
    await sql("update messages set scheduled_for = now() - interval '1 hour' where id = $1", [joana.id]);
    expect((await runCron()).body).toMatchObject({ claimed: 0 });
    expect(zapi.sent.length).toBe(sentBefore);

    // RN-09: novo atendimento do mesmo telefone em 30 dias não gera outro envio
    await register("Joana", "+5521922223333", true);
    await sql("update messages m set scheduled_for = now() - interval '1 minute' from customers c where c.id = m.customer_id and c.phone_e164 = '+5521922223333' and m.id <> $1 and m.status = 'scheduled'", [joana.id]);
    await runCron();
    const second = await message("+5521922223333");
    expect(second.id).not.toBe(joana.id);
    expect(second.status).toBe("skipped_duplicate");
    expect(zapi.sent.length).toBe(sentBefore);

    const { createAdminClient } = await import("@/lib/supabase/admin");
    const { processClaimedMessage } = await import("@/lib/sending/worker");
    const admin = createAdminClient();
    // sem confirmação o banco recusa
    const refused = await admin.rpc("claim_message", { p_message_id: joana.id, p_business_id: businessId });
    expect(refused.data ?? []).toHaveLength(0);
    // com confirmação explícita: reenvia sem nova cobrança
    const { data } = await admin.rpc("claim_message", { p_message_id: joana.id, p_business_id: businessId, p_confirm_uncertain: true });
    expect((await processClaimedMessage(admin, data![0]!, { manual: true })).result).toBe("sent");
    expect(zapi.sent.length).toBe(sentBefore + 1);
    const [ledger] = await sql<{ consumes: number; open: number }>(
      "select count(*) filter (where entry_type = 'consume')::int as consumes, coalesce(-sum(amount), 0)::int as open from credit_ledger where message_id = $1",
      [joana.id],
    );
    expect(ledger).toEqual({ consumes: 1, open: 1 });
    expect(await available()).toBe(before - 1);
  });

  it("créditos: trial vencido segura em paused_billing sem consumir", async () => {
    await register("Lia", "+5521922224444", true);
    const before = await available();
    await sql("update subscriptions set trial_ends_at = now() - interval '1 minute' where business_id = $1", [businessId]);
    await runCron();
    expect((await message("+5521922224444")).status).toBe("paused_billing");
    expect((await openConsumes("+5521922224444")).consumes).toBe(0);
    await sql("update subscriptions set trial_ends_at = now() + interval '1 day' where business_id = $1", [businessId]);
    await sql("update messages m set scheduled_for = now() - interval '1 minute' from customers c where c.id = m.customer_id and c.phone_e164 = '+5521922224444'");
    expect((await runCron()).body).toMatchObject({ sent: 1 });
    expect(await available()).toBe(before - 1);
  });

  it("créditos: sem saldo a mensagem fica em paused_quota e sai quando há crédito", async () => {
    await sql(
      `insert into credit_ledger (business_id, grant_id, entry_type, amount)
       select business_id, id, 'revoke', -remaining from credit_grants where business_id = $1 and source = 'trial'`,
      [businessId],
    );
    expect(await available()).toBe(0);
    await register("Karla", "+5521922225555", true);
    const sentBefore = zapi.sent.length;
    await runCron();
    const karla = await message("+5521922225555");
    expect(karla.status).toBe("paused_quota");
    expect(zapi.sent.length).toBe(sentBefore);
    expect((await openConsumes("+5521922225555")).consumes).toBe(0);

    await sql(
      `insert into credit_grants (business_id, source, quantity, valid_from, expires_at)
       values ($1, 'adjustment', 1, now() - interval '1 minute', now() + interval '30 days')`,
      [businessId],
    );
    await sql("update messages set scheduled_for = now() - interval '1 minute' where id = $1", [karla.id]);
    expect((await runCron()).body).toMatchObject({ sent: 1 });
    expect((await message("+5521922225555")).status).toBe("sent");
    expect(await available()).toBe(0);
    const [neg] = await sql<{ n: number }>("select count(*)::int as n from credit_grants where remaining < 0");
    expect(neg!.n).toBe(0);
  });
});
