import { z } from "zod";
import { OPT_OUT_KEYWORDS } from "@anota/shared";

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
