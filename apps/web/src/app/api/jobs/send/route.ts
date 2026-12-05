import { NextResponse, type NextRequest } from "next/server";
import { getServerConfig } from "@/lib/env";
import { jsonError, secretsMatch } from "@/lib/api";
import { runSendQueue } from "@/lib/sending/worker";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";
export const maxDuration = 60;

// Chamado a cada minuto pelo agendador (pg_cron + pg_net no Supabase, ou Vercel Cron).
// Autenticação: Authorization: Bearer <CRON_SECRET> (o mesmo formato que a Vercel envia).
async function handler(request: NextRequest) {
  const auth = request.headers.get("authorization");
  const token = auth?.startsWith("Bearer ") ? auth.slice(7) : null;
  if (!secretsMatch(token, getServerConfig().cronSecret)) {
    return jsonError(401, "unauthorized", "CRON_SECRET inválido.");
  }
  const startedAt = Date.now();
  try {
    const summary = await runSendQueue(createAdminClient());
    return NextResponse.json({ ok: true, ...summary, ms: Date.now() - startedAt });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.error("[jobs.send]", message);
    return jsonError(500, "send_failed", message);
  }
}

export const GET = handler;
export const POST = handler;
