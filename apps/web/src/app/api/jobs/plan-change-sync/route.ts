import { NextResponse, type NextRequest } from "next/server";
import { getServerConfig } from "@/lib/env";
import { jsonError, secretsMatch } from "@/lib/api";
import { getBillingProvider } from "@/lib/billing";
import { resumePendingPlanChangeSyncs } from "@/lib/billing/resume-plan-change-sync";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";
export const maxDuration = 60;

// Retomada da sincronização de troca de plano (C4b-1), chamada pelo agendador (supabase/cron/schedule-plan-change-sync.sql).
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
    const summary = await resumePendingPlanChangeSyncs(createAdminClient(), () => getBillingProvider());
    return NextResponse.json({ ok: true, ...summary, ms: Date.now() - startedAt });
  } catch (error) {
    console.error("[jobs.plan-change-sync]", error instanceof Error ? error.message : "erro interno");
    return jsonError(500, "plan_change_sync_failed", "Falha ao retomar sincronizações de troca de plano.");
  }
}

export const GET = handler;
export const POST = handler;
