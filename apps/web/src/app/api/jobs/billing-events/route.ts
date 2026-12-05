import { NextResponse, type NextRequest } from "next/server";
import { getServerConfig } from "@/lib/env";
import { jsonError, secretsMatch } from "@/lib/api";
import { getBillingProvider } from "@/lib/billing";
import { recoverBillingEvents } from "@/lib/billing/recover-events";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";
export const maxDuration = 60;

// Recuperação da fila de eventos financeiros (C3d), chamada pelo agendador (supabase/cron/schedule-billing-events.sql).
// Autenticação: Authorization: Bearer <CRON_SECRET>, comparado em tempo constante.
// Resposta só com contagens (nenhum dado de pagamento ou pessoal).
async function handler(request: NextRequest) {
  const auth = request.headers.get("authorization");
  const token = auth?.startsWith("Bearer ") ? auth.slice(7) : null;
  if (!secretsMatch(token, getServerConfig().cronSecret)) {
    return jsonError(401, "unauthorized", "CRON_SECRET inválido.");
  }
  const startedAt = Date.now();
  try {
    const summary = await recoverBillingEvents(createAdminClient(), () => getBillingProvider());
    return NextResponse.json({ ok: true, ...summary, ms: Date.now() - startedAt });
  } catch (error) {
    console.error("[jobs.billing-events]", error instanceof Error ? error.message : "erro interno");
    return jsonError(500, "recovery_failed", "Falha ao processar a fila de eventos financeiros.");
  }
}

export const GET = handler;
export const POST = handler;
