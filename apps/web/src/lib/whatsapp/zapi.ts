// Cliente mínimo da Z-API (https://developer.z-api.io).
// URL: {base}/instances/{instanceId}/token/{token}/{endpoint}; cabeçalho Client-Token se a conta exigir.

import type { SendErrorKind } from "@/lib/sending/decide";

export type ZapiCredentials = { instanceId: string; token: string };
export type ZapiConfig = { baseUrl: string; clientToken?: string; fetch?: typeof fetch; timeoutMs?: number };

export class ZapiError extends Error {
  constructor(
    message: string,
    readonly kind: SendErrorKind,
    readonly httpStatus: number | null,
    /** Sem resposta conclusiva: a mensagem pode ter sido aceita (rede, timeout, 5xx, resposta ilegível). */
    readonly uncertain: boolean = false,
  ) {
    super(message);
    this.name = "ZapiError";
  }
}

/** Classifica a resposta de erro da Z-API para decidir entre reconectar, desistir ou tentar de novo. */
export function classifyZapiError(httpStatus: number | null, bodyText: string): SendErrorKind {
  const text = bodyText.toLowerCase();
  if (text.includes("not connected") || text.includes("restore the session") || text.includes("disconnected")) {
    return "not_connected";
  }
  if (
    httpStatus === 401 ||
    httpStatus === 403 ||
    text.includes("instance not found") ||
    text.includes("invalid token") ||
    text.includes("client-token")
  ) {
    return "auth";
  }
  if (httpStatus === 404 && text.includes("instance")) return "auth";
  if (httpStatus === 400 && (text.includes("phone") || text.includes("number"))) return "invalid_phone";
  return "transient";
}

export function createZapiClient(credentials: ZapiCredentials, config: ZapiConfig) {
  const doFetch = config.fetch ?? fetch;
  const base = `${config.baseUrl.replace(/\/+$/, "")}/instances/${encodeURIComponent(credentials.instanceId)}/token/${encodeURIComponent(credentials.token)}`;

  async function request<T>(method: "GET" | "POST" | "PUT", path: string, body?: unknown): Promise<T> {
    const headers: Record<string, string> = { "Content-Type": "application/json" };
    if (config.clientToken) headers["Client-Token"] = config.clientToken;

    let response: Response;
    try {
      response = await doFetch(`${base}/${path}`, {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
        signal: AbortSignal.timeout(config.timeoutMs ?? 15_000),
        cache: "no-store",
      });
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      throw new ZapiError(`Falha de rede ao chamar a Z-API: ${message}`, "transient", null, true);
    }

    const text = await response.text();
    if (!response.ok) {
      throw new ZapiError(
        `Z-API respondeu ${response.status}: ${text.slice(0, 200)}`,
        classifyZapiError(response.status, text),
        response.status,
        response.status >= 500,
      );
    }
    try {
      return JSON.parse(text) as T;
    } catch {
      throw new ZapiError(`Resposta inválida da Z-API: ${text.slice(0, 200)}`, "transient", response.status, true);
    }
  }

  return {
    /** Estado da instância. `connected: false` com `error` explica o motivo. */
    async getStatus(): Promise<{ connected: boolean; error: string | null; smartphoneConnected: boolean }> {
      const data = await request<{ connected?: boolean; error?: string; smartphoneConnected?: boolean }>("GET", "status");
      return {
        connected: data.connected === true,
        error: data.error ?? null,
        smartphoneConnected: data.smartphoneConnected === true,
      };
    },

    /** QR code como data URI pronto para <img src>. null se a instância já estiver conectada. */
    async getQrCodeImage(): Promise<string | null> {
      const data = await request<{ value?: string; connected?: boolean }>("GET", "qr-code/image");
      if (!data.value) return null;
      return data.value.startsWith("data:") ? data.value : `data:image/png;base64,${data.value}`;
    },

    async sendText(phone: string, message: string): Promise<{ messageId: string; zaapId: string | null }> {
      const data = await request<{ messageId?: string; id?: string; zaapId?: string }>("POST", "send-text", {
        phone,
        message,
      });
      const messageId = data.messageId ?? data.id;
      if (!messageId) throw new ZapiError("Z-API não devolveu o id da mensagem.", "transient", 200, true);
      return { messageId, zaapId: data.zaapId ?? null };
    },

    /** Aponta todos os webhooks da instância (recebidas, status, conexão) para a mesma URL. */
    async updateEveryWebhook(url: string): Promise<void> {
      await request("PUT", "update-every-webhooks", { value: url, notifySentByMe: false });
    },
  };
}

export type ZapiClient = ReturnType<typeof createZapiClient>;
