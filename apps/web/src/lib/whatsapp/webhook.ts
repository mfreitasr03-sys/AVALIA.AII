import { z } from "zod";
import { OPT_OUT_KEYWORDS } from "@avalia/shared";

// Payloads documentados em https://developer.z-api.io/webhooks (campo "momment" é grafado assim pela Z-API).

const received = z.object({
  type: z.literal("ReceivedCallback"),
  instanceId: z.string(),
  messageId: z.string(),
  phone: z.string(),
  fromMe: z.boolean(),
  isGroup: z.boolean().optional().default(false),
  momment: z.number().optional(),
  text: z.object({ message: z.string() }).optional(),
});

const messageStatus = z.object({
  type: z.literal("MessageStatusCallback"),
  instanceId: z.string(),
  status: z.string(),
  ids: z.array(z.string()),
  momment: z.number().optional(),
});

const connected = z.object({
  type: z.literal("ConnectedCallback"),
  instanceId: z.string(),
  connected: z.boolean().optional(),
  phone: z.string().optional(),
  momment: z.number().optional(),
});

const disconnected = z.object({
  type: z.literal("DisconnectedCallback"),
  instanceId: z.string(),
  error: z.string().optional(),
  momment: z.number().optional(),
});

export const zapiWebhookSchema = z.discriminatedUnion("type", [received, messageStatus, connected, disconnected]);
export type ZapiWebhook = z.infer<typeof zapiWebhookSchema>;

/** Chave de idempotência do evento (o mesmo webhook reenviado gera a mesma chave). */
export function webhookEventKey(event: ZapiWebhook): string {
  switch (event.type) {
    case "ReceivedCallback":
      return `received:${event.messageId}`;
    case "MessageStatusCallback":
      return `status:${event.status}:${[...event.ids].sort().join(",")}`;
    case "ConnectedCallback":
      return `connected:${event.instanceId}:${event.momment ?? "na"}`;
    case "DisconnectedCallback":
      return `disconnected:${event.instanceId}:${event.momment ?? "na"}`;
  }
}

function normalizeText(text: string): string {
  return text
    .normalize("NFD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9 ]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

/** RN-12: a mensagem inteira precisa ser a palavra (evita "vou sair mais cedo"). */
export function isOptOutText(text: string): boolean {
  return (OPT_OUT_KEYWORDS as readonly string[]).includes(normalizeText(text));
}

/** "5521999991234" → "+5521999991234"; ids @lid ou de grupo → null. */
export function phoneFromZapi(phone: string): string | null {
  return /^\d{10,15}$/.test(phone) ? `+${phone}` : null;
}

/** Status da Z-API → colunas de entrega/leitura. */
export function deliveryUpdateFor(status: string): "delivered" | "read" | null {
  const s = status.toUpperCase();
  if (s === "RECEIVED") return "delivered";
  if (s === "READ" || s === "PLAYED") return "read";
  return null;
}

// ---------------------------------------------------------------------------
// Registro mínimo (LGPD)
// ---------------------------------------------------------------------------

type ReceivedEvent = Extract<ZapiWebhook, { type: "ReceivedCallback" }>;

/**
 * RN-12: a mensagem recebida é um pedido de descadastro que conseguimos atender
 * (não é nossa, não é de grupo, é só a palavra e o telefone é identificável).
 */
export function isOptOutRequest(event: ReceivedEvent): boolean {
  return (
    !event.fromMe &&
    !event.isGroup &&
    event.text !== undefined &&
    isOptOutText(event.text.message) &&
    phoneFromZapi(event.phone) !== null
  );
}

export type WebhookMetadata = Record<string, string | number | boolean | string[] | null>;

export type WebhookRecord = {
  externalId: string;
  eventType: ZapiWebhook["type"];
  /** Só metadados operacionais: nunca texto de mensagem nem telefone. */
  metadata: WebhookMetadata;
};

/**
 * Decide se o evento precisa ser registrado e processado e quais metadados guardar.
 * Mensagens recebidas que não são descadastro devolvem null: não são armazenadas nem processadas.
 * O texto e o telefone ficam só em memória, durante o processamento.
 */
export function toWebhookRecord(event: ZapiWebhook): WebhookRecord | null {
  const base = { externalId: webhookEventKey(event), eventType: event.type };
  switch (event.type) {
    case "ReceivedCallback":
      if (!isOptOutRequest(event)) return null;
      return {
        ...base,
        metadata: { instanceId: event.instanceId, messageId: event.messageId, command: "opt_out", momment: event.momment ?? null },
      };
    case "MessageStatusCallback":
      return {
        ...base,
        metadata: { instanceId: event.instanceId, status: event.status, ids: event.ids, momment: event.momment ?? null },
      };
    case "ConnectedCallback":
      return {
        ...base,
        metadata: { instanceId: event.instanceId, connected: event.connected ?? true, momment: event.momment ?? null },
      };
    case "DisconnectedCallback":
      return {
        ...base,
        metadata: { instanceId: event.instanceId, error: event.error ?? null, momment: event.momment ?? null },
      };
  }
}
