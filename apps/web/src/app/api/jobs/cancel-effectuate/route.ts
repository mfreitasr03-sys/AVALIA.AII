import { NextResponse, type NextRequest } from "next/server";

// Job de efetivação do cancelamento no provedor (C4b-3, E8): pedido pendente sem confirmação
// (PUT endDate = cancel_at − 1 + remoção das cobranças futuras) e pedido revertido com o flag
// setado (limpeza do endDate + restore das cobranças removidas). Mesmo padrão da C4b-1:
// Bearer CRON_SECRET, teto de 10 por execução, orçamento de 40 s.
import { createAdminClient } from "@/lib/supabase/admin";
import { getBillingProvider } from "@/lib/billing";
import { resumePendingCancelEffectuations } from "@/lib/billing/effectuate-cancellation";

export const maxDuration = 60;

export async function POST(request: NextRequest) {
  const auth = request.headers.get("authorization");
  if (!process.env.CRON_SECRET || auth !== `Bearer ${process.env.CRON_SECRET}`) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  }
  try {
    const admin = createAdminClient();
    const result = await resumePendingCancelEffectuations(admin, () => getBillingProvider());
    return NextResponse.json(result, { status: 200 });
  } catch (e) {
    const message = e instanceof Error ? e.message : "erro interno";
    return NextResponse.json({ error: message }, { status: 500 });
  }
}
