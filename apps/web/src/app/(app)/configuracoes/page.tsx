import type { Metadata } from "next";
import { DeleteAccountCard } from "@/components/features/settings/delete-account-card";
import { MessageSettingsForm } from "@/components/features/settings/message-settings-form";
import { WhatsappCard } from "@/components/features/settings/whatsapp-card";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { requireReadyBusiness } from "@/lib/business";
import { createClient } from "@/lib/supabase/server";
import { loadTemplateBody } from "@/lib/templates";

export const metadata: Metadata = { title: "Configurações" };

export default async function SettingsPage() {
  const { business } = await requireReadyBusiness();
  const supabase = createClient();
  const [{ data: connection }, body] = await Promise.all([
    supabase.from("whatsapp_connections").select("instance_id, status, last_error, phone_e164").maybeSingle(),
    loadTemplateBody(supabase, business.id, business.segment),
  ]);

  return (
    <div className="mx-auto max-w-2xl space-y-6">
      <h1 className="text-2xl font-semibold">Configurações</h1>

      <Card>
        <CardHeader>
          <CardTitle className="text-lg">WhatsApp</CardTitle>
          <CardDescription>Os pedidos de avaliação saem do número conectado aqui (Z-API).</CardDescription>
        </CardHeader>
        <CardContent>
          <WhatsappCard
            instanceId={connection?.instance_id ?? ""}
            initial={{
              status: connection?.status ?? null,
              lastError: connection?.last_error ?? null,
              phone: connection?.phone_e164 ?? null,
            }}
          />
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Mensagem e horário</CardTitle>
          <CardDescription>O texto enviado e quando ele sai.</CardDescription>
        </CardHeader>
        <CardContent>
          <MessageSettingsForm
            body={body}
            businessName={business.name}
            delayHours={Math.round(business.delay_minutes / 60)}
            windowStart={business.send_window_start.slice(0, 5)}
            windowEnd={business.send_window_end.slice(0, 5)}
          />
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Conta</CardTitle>
          <CardDescription>Exclusão da conta e dos dados do negócio.</CardDescription>
        </CardHeader>
        <CardContent>
          <DeleteAccountCard />
        </CardContent>
      </Card>
    </div>
  );
}
