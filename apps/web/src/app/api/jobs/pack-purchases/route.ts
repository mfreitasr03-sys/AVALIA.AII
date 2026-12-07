import { NextResponse, type NextRequest } from "next/server";
import { getServerConfig } from "@/lib/env";
import { jsonError, secretsMatch } from "@/lib/api";
import { getBillingProvider } from "@/lib/billing";
import { resumeUnconfirmedPackPurchases } from "@/lib/billing/resume-pack-purchases";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";
export const maxDuration = 60;

// Retomada das compras de pacote com criação incerta (C4e), chamada pelo agendador
// (supabase/cron/schedule-pack-purchases.sql). Reconcilia pela busca no provedor; nunca cria cobrança.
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
    const summary = await resumeUnconfirmedPackPurchases(createAdminClient(), () => getBillingProvider());
    return NextResponse.json({ ok: true, ...summary, ms: Date.now() - startedAt });
  } catch (error) {
    console.error("[jobs.pack-purchases]", error instanceof Error ? error.message : "erro interno");
    return jsonError(500, "pack_purchases_failed", "Falha ao retomar compras de pacote.");
  }
}

export const GET = handler;
export const POST = handler;
