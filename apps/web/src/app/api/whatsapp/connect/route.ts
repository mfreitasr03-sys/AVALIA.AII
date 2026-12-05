import { NextResponse } from "next/server";
import { jsonError, sessionBusinessId } from "@/lib/api";
import { createAdminClient } from "@/lib/supabase/admin";
import { syncConnection } from "@/lib/whatsapp/service";

export const dynamic = "force-dynamic";

/** "Conectar" / "Reconectar": valida as credenciais na Z-API e devolve o QR code quando preciso. */
export async function POST() {
  const businessId = await sessionBusinessId();
  if (!businessId) return jsonError(401, "unauthorized", "Faça login novamente.");

  const view = await syncConnection(createAdminClient(), businessId, { withQr: true });
  if (view.status === null) {
    return jsonError(400, "missing_credentials", "Salve o ID da instância e o token da Z-API primeiro.");
  }
  return NextResponse.json(view);
}
