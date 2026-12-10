import "server-only";
import type { WhatsappStatus } from "@avalia/shared";
import { getAppUrl, getServerConfig, MissingConfigError, requireZapiClientToken } from "@/lib/env";
import type { AdminClient } from "@/lib/supabase/admin";
import type { WhatsappConnectionRow } from "@/types/database";
import { nextConnectionState, type ConnectionEvent } from "./connection-state";
import { createZapiClient, ZapiError, type ZapiClient } from "./zapi";

const AUTH_ERROR_MESSAGE = "ID da instância ou token da Z-API inválidos. Confira no painel da Z-API e salve de novo.";

export type ConnectionView = {
  status: WhatsappStatus | null;
  lastError: string | null;
  phone: string | null;
  qr?: string | null;
};

export async function getConnection(admin: AdminClient, businessId: string): Promise<WhatsappConnectionRow | null> {
  const { data } = await admin.from("whatsapp_connections").select("*").eq("business_id", businessId).maybeSingle();
  return data;
}

/** Aplica um evento da máquina de estados e grava só se algo mudou. */
export async function applyConnectionEvent(
  admin: AdminClient,
  connection: WhatsappConnectionRow,
  event: ConnectionEvent,
): Promise<WhatsappConnectionRow> {
  const next = nextConnectionState({ status: connection.status, lastError: connection.last_error }, event);
  const phone = event.type === "connected" && event.phone ? `+${event.phone.replace(/\D/g, "")}` : connection.phone_e164;
  if (next.status === connection.status && next.lastError === connection.last_error && phone === connection.phone_e164) {
    return connection;
  }
  const update = {
    status: next.status,
    last_error: next.lastError,
    phone_e164: phone,
    ...(next.status !== connection.status ? { status_changed_at: new Date().toISOString() } : {}),
  };
  const { data, error } = await admin
    .from("whatsapp_connections")
    .update(update)
    .eq("id", connection.id)
    .select("*")
    .single();
  if (error || !data) throw new Error(`Falha ao atualizar conexão: ${error?.message ?? "sem linha"}`);
  return data;
}

export async function zapiClientFor(admin: AdminClient, businessId: string): Promise<ZapiClient | null> {
  const { data, error } = await admin.rpc("get_whatsapp_credentials", { p_business_id: businessId });
  if (error) throw new Error(`Falha ao ler credenciais: ${error.message}`);
  const creds = data?.[0];
  if (!creds) return null;
  const config = getServerConfig();
  return createZapiClient(
    { instanceId: creds.instance_id, token: creds.token },
    { baseUrl: config.zapiBaseUrl, clientToken: requireZapiClientToken() },
  );
}

/** URL dos webhooks da Z-API. A Z-API não assina os webhooks: o segredo vai na URL. */
export function webhookUrl(): string | null {
  const { zapiWebhookSecret } = getServerConfig();
  const appUrl = getAppUrl();
  if (!zapiWebhookSecret || !appUrl.startsWith("https://")) return null; // Z-API só aceita HTTPS
  return `${appUrl.replace(/\/+$/, "")}/api/webhooks/zapi?secret=${encodeURIComponent(zapiWebhookSecret)}`;
}

async function ensureWebhooks(admin: AdminClient, connection: WhatsappConnectionRow, client: ZapiClient): Promise<void> {
  const url = webhookUrl();
  if (!url || connection.webhooks_registered_at) return;
  try {
    await client.updateEveryWebhook(url);
    await admin
      .from("whatsapp_connections")
      .update({ webhooks_registered_at: new Date().toISOString() })
      .eq("id", connection.id);
  } catch (error) {
    console.error("[whatsapp.webhooks]", error instanceof Error ? error.message : error);
  }
}

function toView(connection: WhatsappConnectionRow, qr?: string | null): ConnectionView {
  return { status: connection.status, lastError: connection.last_error, phone: connection.phone_e164, qr };
}

/**
 * Consulta a Z-API e avança a máquina de estados.
 * withQr: pede um QR code novo quando a instância não está conectada ("Conectar" / "Reconectar").
 */
export async function syncConnection(
  admin: AdminClient,
  businessId: string,
  options: { withQr: boolean },
): Promise<ConnectionView> {
  let connection = await getConnection(admin, businessId);
  if (!connection) return { status: null, lastError: null, phone: null };

  let client: ZapiClient | null;
  try {
    client = await zapiClientFor(admin, businessId);
  } catch (error) {
    if (error instanceof MissingConfigError) {
      // Problema do servidor, não da conexão do dono: não muda o estado gravado.
      console.error("[whatsapp.sync]", error.message);
      return { ...toView(connection), lastError: error.message };
    }
    throw error;
  }
  if (!client) return toView(connection);

  try {
    const status = await client.getStatus();
    if (status.connected) {
      connection = await applyConnectionEvent(admin, connection, { type: "connected" });
      await ensureWebhooks(admin, connection, client);
      return toView(connection);
    }
    if (options.withQr) {
      const qr = await client.getQrCodeImage();
      connection = await applyConnectionEvent(admin, connection, { type: "reconnect" });
      await ensureWebhooks(admin, connection, client);
      return toView(connection, qr);
    }
    if (connection.status === "connected") {
      connection = await applyConnectionEvent(admin, connection, { type: "disconnected", error: status.error });
    }
    return toView(connection);
  } catch (error) {
    if (error instanceof ZapiError && error.kind === "auth") {
      connection = await applyConnectionEvent(admin, connection, { type: "auth_failed", error: AUTH_ERROR_MESSAGE });
      return toView(connection);
    }
    const message = error instanceof Error ? error.message : String(error);
    console.error("[whatsapp.sync]", message);
    connection = await applyConnectionEvent(admin, connection, {
      type: "check_failed",
      error: "Não foi possível falar com a Z-API agora. Tente de novo em instantes.",
    });
    return toView(connection);
  }
}
