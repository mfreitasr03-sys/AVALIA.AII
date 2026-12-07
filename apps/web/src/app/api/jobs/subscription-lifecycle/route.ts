import { NextResponse, type NextRequest } from "next/server";
import { getServerConfig } from "@/lib/env";
import { jsonError, secretsMatch } from "@/lib/api";
import { runSubscriptionLifecycle } from "@/lib/billing/subscription-lifecycle";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";
export const maxDuration = 60;

// Ciclo de vida da assinatura (C4d), chamado pelo agendador (supabase/cron/schedule-subscription-lifecycle.sql).
// Autenticação: Authorization: Bearer <CRON_SECRET>, comparado em tempo constante.
// Resposta só com contagens (nenhum dado de negócio ou pessoal).
async function handler(request: NextRequest) {
  const auth = request.headers.get("authorization");
  const token = auth?.startsWith("Bearer ") ? auth.slice(7) : null;
  if (!secretsMatch(token, getServerConfig().cronSecret)) {
    return jsonError(401, "unauthorized", "CRON_SECRET inválido.");
  }
  const startedAt = Date.now();
  try {
    const summary = await runSubscriptionLifecycle(createAdminClient());
    return NextResponse.json({ ok: true, ...summary, ms: Date.now() - startedAt });
  } catch (error) {
    console.error("[jobs.subscription-lifecycle]", error instanceof Error ? error.message : "erro interno");
    return jsonError(500, "lifecycle_failed", "Falha ao processar o ciclo de vida das assinaturas.");
  }
}

export const GET = handler;
export const POST = handler;
