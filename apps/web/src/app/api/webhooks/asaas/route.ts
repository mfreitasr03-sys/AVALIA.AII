import { NextResponse, type NextRequest } from "next/server";
import { jsonError, secretsMatch } from "@/lib/api";
import { getBillingProvider } from "@/lib/billing";
import { normalizeAsaasEvent } from "@/lib/billing/asaas-events";
import { toEventMetadata } from "@/lib/billing/asaas-webhook";
import { BILLING_PROVIDER, processBillingEvent } from "@/lib/billing/process-events";
import { getBillingConfig } from "@/lib/env";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";
export const maxDuration = 30;

// Webhook de cobranças do Asaas.
// O Asaas não assina o corpo: a autenticação é o token configurado no webhook, enviado no cabeçalho
// asaas-access-token e comparado em tempo constante com ASAAS_WEBHOOK_TOKEN (use HTTPS; allowlist de IP
// do Asaas é defesa adicional na borda).
//
// 1. autentica → 2. valida e normaliza (Zod, sem dados pessoais) → 3. grava em webhook_events ANTES de
// responder sucesso (idempotente por id do evento) → 4. processa só este evento (pendentes antigos são
// retomados pelo job /api/jobs/billing-events) →
// 5. responde 200. Falha de processamento NÃO vira erro HTTP: o evento fica pendente para nova tentativa
// (respostas não-2xx fazem o Asaas penalizar/pausar a fila). Só falha ao GRAVAR responde 500.
export async function POST(request: NextRequest) {
  const expected = getBillingConfig().asaasWebhookToken;
  if (!expected) {
    console.error("[webhook.asaas] ASAAS_WEBHOOK_TOKEN não configurado");
    return jsonError(503, "not_configured", "Webhook de pagamentos não configurado.");
  }
  if (!secretsMatch(request.headers.get("asaas-access-token"), expected)) {
    return jsonError(401, "unauthorized", "Token do webhook inválido.");
  }

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return jsonError(400, "invalid_json", "Corpo inválido.");
  }

  const normalized = normalizeAsaasEvent(body);
  if (!normalized.ok) {
    // Só os caminhos dos campos (nunca valores) vão para o log.
    console.error("[webhook.asaas] payload inválido:", normalized.issues.join(", "));
    return jsonError(400, "invalid_payload", "Evento inválido.");
  }
  const event = normalized.event;
  const metadata = toEventMetadata(event);
  if (!metadata) return NextResponse.json({ ignored: true, kind: event.kind });

  const admin = createAdminClient();
  const { error: insertError } = await admin.from("webhook_events").insert({
    provider: BILLING_PROVIDER,
    external_id: event.eventId,
    event_type: event.eventType,
    payload: metadata,
  });
  let duplicate = false;
  if (insertError) {
    if (insertError.code !== "23505") {
      console.error("[webhook.asaas.persist]", insertError.code, insertError.message);
      return jsonError(500, "persist_failed", "Falha ao registrar o evento.");
    }
    duplicate = true; // mesmo id de evento: já gravado (processado ou pendente)
  }

  // Evento gravado: daqui em diante a resposta é 200. O processamento é melhor-esforço.
  let processed: Awaited<ReturnType<typeof processBillingEvent>> | null = null;
  try {
    processed = await processBillingEvent(admin, () => getBillingProvider(), event.eventId);
  } catch (error) {
    console.error("[webhook.asaas.process]", error instanceof Error ? error.message : "erro interno");
  }

  const { data: row } = await admin
    .from("webhook_events")
    .select("processed_at, result")
    .eq("provider", BILLING_PROVIDER)
    .eq("external_id", event.eventId)
    .maybeSingle();

  return NextResponse.json({
    received: true,
    duplicate,
    processed: Boolean(row?.processed_at),
    result: row?.result ?? null,
    queue: processed,
  });
}
