import { NextResponse } from "next/server";
import { jsonError, sessionBusinessId } from "@/lib/api";
import { createAdminClient } from "@/lib/supabase/admin";
import { syncConnection } from "@/lib/whatsapp/service";

export const dynamic = "force-dynamic";

/** Consultado a cada poucos segundos enquanto o QR code está na tela. */
export async function GET() {
  const businessId = await sessionBusinessId();
  if (!businessId) return jsonError(401, "unauthorized", "Faça login novamente.");
  return NextResponse.json(await syncConnection(createAdminClient(), businessId, { withQr: false }));
}
