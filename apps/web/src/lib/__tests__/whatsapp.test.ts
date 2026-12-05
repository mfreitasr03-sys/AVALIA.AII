import { describe, expect, it, vi } from "vitest";
import { nextConnectionState } from "@/lib/whatsapp/connection-state";
import { classifyZapiError, createZapiClient, ZapiError } from "@/lib/whatsapp/zapi";
import {
  deliveryUpdateFor,
  isOptOutRequest,
  isOptOutText,
  phoneFromZapi,
  toWebhookRecord,
  webhookEventKey,
  zapiWebhookSchema,
} from "@/lib/whatsapp/webhook";
import { buildShortLink, firstName, generateMessageToken, renderMessage, toZapiPhone } from "@/lib/sending/render";

describe("máquina de estados da conexão", () => {
  const pending = { status: "pending_qr" as const, lastError: null };

  it("pending_qr → connected → disconnected → reconnect → pending_qr", () => {
    const c = nextConnectionState(pending, { type: "connected" });
    expect(c).toEqual({ status: "connected", lastError: null });
    const d = nextConnectionState(c, { type: "disconnected", error: "Device has been disconnected" });
    expect(d).toEqual({ status: "disconnected", lastError: "Device has been disconnected" });
    expect(nextConnectionState(d, { type: "reconnect" })).toEqual(pending);
  });

  it("token inválido → error → reconectar volta a pending_qr", () => {
    const e = nextConnectionState(pending, { type: "auth_failed", error: "ID ou token inválidos" });
    expect(e).toEqual({ status: "error", lastError: "ID ou token inválidos" });
    expect(nextConnectionState(e, { type: "reconnect" })).toEqual(pending);
    expect(nextConnectionState(e, { type: "connected" })).toEqual({ status: "connected", lastError: null });
  });

  it("desconexão antes de ler o QR continua aguardando", () => {
    expect(nextConnectionState(pending, { type: "disconnected" })).toEqual(pending);
  });

  it("falha de rede não muda o estado", () => {
    expect(nextConnectionState({ status: "connected", lastError: null }, { type: "check_failed", error: "timeout" })).toEqual({
      status: "connected",
      lastError: "timeout",
    });
  });
});

describe("Z-API: classificação de erro", () => {
  it.each([
    [400, '{"error":"You are not connected"}', "not_connected"],
    [401, "unauthorized", "auth"],
    [403, '{"error":"your client-token is not configured"}', "auth"],
    [404, '{"error":"Instance not found"}', "auth"],
    [400, '{"error":"phone invalid"}', "invalid_phone"],
    [500, "internal", "transient"],
    [null, "fetch failed", "transient"],
  ] as const)("%s %s → %s", (status, body, kind) => {
    expect(classifyZapiError(status, body)).toBe(kind);
  });
});

describe("Z-API: cliente", () => {
  const creds = { instanceId: "INST123456", token: "TOKEN123456" };

  it("monta URL, cabeçalhos e corpo do send-text", async () => {
    const fetchMock = vi.fn(async () => new Response(JSON.stringify({ zaapId: "z1", messageId: "m1", id: "m1" })));
    const client = createZapiClient(creds, { baseUrl: "https://api.z-api.io/", clientToken: "CT", fetch: fetchMock });
    await expect(client.sendText("5521999991234", "oi")).resolves.toEqual({ messageId: "m1", zaapId: "z1" });
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe("https://api.z-api.io/instances/INST123456/token/TOKEN123456/send-text");
    expect(init.method).toBe("POST");
    expect((init.headers as Record<string, string>)["Client-Token"]).toBe("CT");
    expect(JSON.parse(String(init.body))).toEqual({ phone: "5521999991234", message: "oi" });
  });

  it("erro HTTP vira ZapiError classificado", async () => {
    const fetchMock = vi.fn(async () => new Response('{"error":"Instance not found"}', { status: 404 }));
    const client = createZapiClient(creds, { baseUrl: "https://api.z-api.io", fetch: fetchMock });
    await expect(client.getStatus()).rejects.toMatchObject({ name: "ZapiError", kind: "auth", httpStatus: 404 });
  });

  it("falha de rede vira erro transitório", async () => {
    const fetchMock = vi.fn(async () => {
      throw new TypeError("fetch failed");
    });
    const client = createZapiClient(creds, { baseUrl: "https://api.z-api.io", fetch: fetchMock });
    const error = await client.sendText("55", "x").catch((e: unknown) => e);
    expect(error).toBeInstanceOf(ZapiError);
    expect((error as ZapiError).kind).toBe("transient");
  });

  it("envio: só a recusa respondida pela Z-API é confirmada; rede, 5xx e resposta ilegível são incertos", async () => {
    const send = async (impl: () => Promise<Response>) =>
      (await createZapiClient(creds, { baseUrl: "https://x", fetch: vi.fn(impl) })
        .sendText("55", "x")
        .catch((e: unknown) => e)) as ZapiError;
    expect((await send(async () => { throw new TypeError("fetch failed"); })).uncertain).toBe(true);
    expect((await send(async () => new Response("erro", { status: 502 }))).uncertain).toBe(true);
    expect((await send(async () => new Response("<html>", { status: 200 }))).uncertain).toBe(true);
    expect((await send(async () => new Response("{}", { status: 200 }))).uncertain).toBe(true); // sem id da mensagem
    const refused = await send(async () => new Response('{"error":"phone invalid number"}', { status: 400 }));
    expect(refused.uncertain).toBe(false);
    expect(refused.kind).toBe("invalid_phone");
    expect((await send(async () => new Response("rate limit", { status: 429 }))).uncertain).toBe(false);
  });

  it("QR code sempre como data URI", async () => {
    const raw = vi.fn(async () => new Response(JSON.stringify({ value: "iVBORw0KGgo" })));
    await expect(createZapiClient(creds, { baseUrl: "https://x", fetch: raw }).getQrCodeImage()).resolves.toBe(
      "data:image/png;base64,iVBORw0KGgo",
    );
    const uri = vi.fn(async () => new Response(JSON.stringify({ value: "data:image/png;base64,AAA" })));
    await expect(createZapiClient(creds, { baseUrl: "https://x", fetch: uri }).getQrCodeImage()).resolves.toBe(
      "data:image/png;base64,AAA",
    );
  });
});

describe("webhooks da Z-API", () => {
  it("lê mensagem recebida (payload da documentação)", () => {
    const event = zapiWebhookSchema.parse({
      isStatusReply: false,
      senderLid: "81896604192873@lid",
      instanceId: "A20DA9C0183A2D35A260F53F5D2B9244",
      messageId: "A20DA9C0183A2D35A260F53F5D2B9244",
      phone: "5544999999999",
      fromMe: false,
      momment: 1632228638000,
      status: "RECEIVED",
      type: "ReceivedCallback",
      isGroup: false,
      text: { message: "SAIR" },
    });
    expect(event.type).toBe("ReceivedCallback");
    expect(webhookEventKey(event)).toBe("received:A20DA9C0183A2D35A260F53F5D2B9244");
  });

  it("lê status, conexão e desconexão", () => {
    expect(
      zapiWebhookSchema.parse({ type: "MessageStatusCallback", instanceId: "i", status: "READ", ids: ["b", "a"], momment: 1 }),
    ).toMatchObject({ status: "READ" });
    expect(zapiWebhookSchema.parse({ type: "ConnectedCallback", instanceId: "i", connected: true, phone: "5544999999999" }).type).toBe(
      "ConnectedCallback",
    );
    expect(
      zapiWebhookSchema.parse({ type: "DisconnectedCallback", instanceId: "i", disconnected: true, error: "Device has been disconnected" }),
    ).toMatchObject({ error: "Device has been disconnected" });
    expect(zapiWebhookSchema.safeParse({ type: "PresenceChatCallback", instanceId: "i" }).success).toBe(false);
  });

  it("RN-12: só a palavra inteira descadastra", () => {
    for (const text of ["SAIR", "sair", " Sair! ", "Parar", "PARAR.", "stop", "Sáir"]) expect(isOptOutText(text)).toBe(true);
    for (const text of ["vou sair mais cedo", "não quero parar", "obrigado", ""]) expect(isOptOutText(text)).toBe(false);
  });

  it("telefone da Z-API para E.164; @lid é ignorado", () => {
    expect(phoneFromZapi("5521999991234")).toBe("+5521999991234");
    expect(phoneFromZapi("81896604192873@lid")).toBeNull();
    expect(phoneFromZapi("120363019502650977-group")).toBeNull();
  });

  it("status de entrega e leitura", () => {
    expect(deliveryUpdateFor("RECEIVED")).toBe("delivered");
    expect(deliveryUpdateFor("READ")).toBe("read");
    expect(deliveryUpdateFor("PLAYED")).toBe("read");
    expect(deliveryUpdateFor("SENT")).toBeNull();
  });
});

describe("montagem da mensagem", () => {
  it("usa o primeiro nome, o link curto e o rodapé de descadastro", () => {
    const text = renderMessage("Oi, {nome_cliente}! Aqui é do {nome_negocio}: {link_avaliacao}", {
      customerName: "ana maria souza",
      businessName: "Salão da Ana",
      link: buildShortLink("https://anota.ai/", "k7Qm2xPa"),
    });
    expect(text).toBe("Oi, Ana! Aqui é do Salão da Ana: https://anota.ai/r/k7Qm2xPa\n\nPara não receber mais mensagens, responda SAIR.");
  });

  it("token de 8 caracteres aceito pelo banco", () => {
    for (let i = 0; i < 50; i += 1) expect(generateMessageToken()).toMatch(/^[A-Za-z0-9]{8}$/);
  });

  it("helpers", () => {
    expect(firstName("  JOÃO  pedro")).toBe("João");
    expect(toZapiPhone("+5521999991234")).toBe("5521999991234");
  });
});

describe("registro mínimo de webhooks (LGPD)", () => {
  const received = (text: string, extra: Record<string, unknown> = {}) =>
    zapiWebhookSchema.parse({
      type: "ReceivedCallback",
      instanceId: "INST1",
      messageId: "MSG-1",
      phone: "5521977776666",
      fromMe: false,
      isGroup: false,
      momment: 10,
      text: { message: text },
      ...extra,
    });

  it("SAIR vira registro só com metadados: sem texto e sem telefone", () => {
    const record = toWebhookRecord(received("Sair"));
    expect(record).toEqual({
      externalId: "received:MSG-1",
      eventType: "ReceivedCallback",
      metadata: { instanceId: "INST1", messageId: "MSG-1", command: "opt_out", momment: 10 },
    });
    const serialized = JSON.stringify(record);
    expect(serialized).not.toMatch(/sair/i);
    expect(serialized).not.toContain("977776666");
  });

  it("conversa comum não é registrada nem processada", () => {
    expect(toWebhookRecord(received("Oi, meu CPF é 123.456.789-00, posso remarcar?"))).toBeNull();
    expect(toWebhookRecord(received("vou sair mais cedo hoje"))).toBeNull();
  });

  it("SAIR enviado pelo próprio negócio, em grupo ou de telefone não identificável não é registrado", () => {
    expect(toWebhookRecord(received("SAIR", { fromMe: true }))).toBeNull();
    expect(toWebhookRecord(received("SAIR", { isGroup: true }))).toBeNull();
    expect(toWebhookRecord(received("SAIR", { phone: "81896604192873@lid" }))).toBeNull();
    expect(isOptOutRequest(received("SAIR") as Parameters<typeof isOptOutRequest>[0])).toBe(true);
  });

  it("status de entrega guarda só ids e status (mesma chave de idempotência)", () => {
    const event = zapiWebhookSchema.parse({ type: "MessageStatusCallback", instanceId: "INST1", status: "READ", ids: ["b", "a"], momment: 5, phone: "5521977776666" });
    expect(toWebhookRecord(event)).toEqual({
      externalId: webhookEventKey(event),
      eventType: "MessageStatusCallback",
      metadata: { instanceId: "INST1", status: "READ", ids: ["b", "a"], momment: 5 },
    });
  });

  it("conexão e desconexão não guardam o telefone", () => {
    const connected = toWebhookRecord(zapiWebhookSchema.parse({ type: "ConnectedCallback", instanceId: "INST1", connected: true, phone: "5521988887777", momment: 1 }));
    expect(connected?.metadata).toEqual({ instanceId: "INST1", connected: true, momment: 1 });
    const disconnected = toWebhookRecord(zapiWebhookSchema.parse({ type: "DisconnectedCallback", instanceId: "INST1", error: "Device has been disconnected", momment: 2 }));
    expect(disconnected?.metadata).toEqual({ instanceId: "INST1", error: "Device has been disconnected", momment: 2 });
  });
});
