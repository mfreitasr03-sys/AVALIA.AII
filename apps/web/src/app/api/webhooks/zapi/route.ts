import { NextResponse, type NextRequest } from "next/server";
import { getServerConfig } from "@/lib/env";
import { jsonError, secretsMatch } from "@/lib/api";
import { createAdminClient, type AdminClient } from "@/lib/supabase/admin";
import { applyConnectionEvent } from "@/lib/whatsapp/service";
import {
  deliveryUpdateFor,
  isOptOutText,
  phoneFromZapi,
  webhookEventKey,
  zapiWebhookSchema,
  type ZapiWebhook,
} from "@/lib/whatsapp/webhook";
import type { WhatsappConnectionRow } from "@/types/database";

export const dynamic = "force-dynamic";

// Todos os webhooks da Z-API (recebidas, status, conexão, desconexão) chegam aqui.
// A Z-API não assina os webhooks: a autenticação é o segredo na URL (?secret=).
export async function POST(request: NextRequest) {
  if (!secretsMatch(request.nextUrl.searchParams.get("secret"), getServerConfig().zapiWebhookSecret)) {
    return jsonError(401, "unauthorized", "Segredo do webhook inválido.");
  }

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return jsonError(400, "invalid_json", "Corpo inválido.");
  }

  const parsed = zapiWebhookSchema.safeParse(body);
  if (!parsed.success) return NextResponse.json({ ignored: true }); // tipos que não usamos (presença etc.)
  const event = parsed.data;

  const admin = createAdminClient();

  // Idempotência: o mesmo evento reenviado é ignorado.
  const { data: logged, error: logError } = await admin
    .from("webhook_events")
    .insert({ provider: "zapi", external_id: webhookEventKey(event), event_type: event.type, payload: body })
    .select("id")
    .single();
  if (logError) {
    if (logError.code === "23505") return NextResponse.json({ duplicate: true });
    console.error("[webhook.zapi.log]", logError.message);
    return jsonError(500, "log_failed", "Falha ao registrar o evento.");
  }

  const { data: connection } = await admin
    .from("whatsapp_connections")
    .select("*")
    .eq("instance_id", event.instanceId)
    .maybeSingle();

  try {
    if (connection) await handle(admin, connection, event);
    await admin.from("webhook_events").update({ processed_at: new Date().toISOString() }).eq("id", logged.id);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.error("[webhook.zapi]", event.type, message);
    await admin.from("webhook_events").update({ error: message }).eq("id", logged.id);
    return jsonError(500, "processing_failed", "Falha ao processar o evento.");
  }

  return NextResponse.json({ ok: true, matched: Boolean(connection) });
}

async function handle(admin: AdminClient, connection: WhatsappConnectionRow, event: ZapiWebhook): Promise<void> {
  const businessId = connection.business_id;

  switch (event.type) {
    case "ConnectedCallback":
      await applyConnectionEvent(admin, connection, { type: "connected", phone: event.phone ?? null });
      return;

    case "DisconnectedCallback":
      await applyConnectionEvent(admin, connection, { type: "disconnected", error: event.error ?? null });
      return;

    case "MessageStatusCallback": {
      const update = deliveryUpdateFor(event.status);
      if (!update || event.ids.length === 0) return;
      const now = new Date().toISOString();
      // Entregue: só preenche se ainda não tinha. Lido: também marca como entregue.
      await admin
        .from("messages")
        .update({ delivered_at: now })
        .eq("business_id", businessId)
        .in("provider_message_id", event.ids)
        .is("delivered_at", null);
      if (update === "read") {
        await admin
          .from("messages")
          .update({ read_at: now })
          .eq("business_id", businessId)
          .in("provider_message_id", event.ids)
          .is("read_at", null);
      }
      return;
    }

    case "ReceivedCallback": {
      // RN-12: "SAIR", "PARAR" ou "STOP" descadastra o telefone naquele negócio.
      if (event.fromMe || event.isGroup || !event.text || !isOptOutText(event.text.message)) return;
      const phone = phoneFromZapi(event.phone);
      if (!phone) return;
      const { error } = await admin.rpc("register_opt_out", {
        p_business_id: businessId,
        p_phone_e164: phone,
        p_source: "whatsapp_reply",
      });
      if (error) throw new Error(`register_opt_out: ${error.message}`);
      return;
    }
  }
}
