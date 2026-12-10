import type { Metadata } from "next";
import Link from "next/link";
import { SEND_RULES } from "@avalia/shared";
import { Alert } from "@/components/ui/alert";
import { Card, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { requireReadyBusiness } from "@/lib/business";
import { startOfLocalMonth } from "@/lib/sending/schedule";
import { createClient } from "@/lib/supabase/server";
import { CONNECTION_LABELS } from "@/lib/whatsapp/connection-state";

export const metadata: Metadata = { title: "Painel" };

const MS_PER_DAY = 86_400_000;

export default async function DashboardPage() {
  const { business } = await requireReadyBusiness();
  const supabase = createClient();
  const monthStart = startOfLocalMonth(new Date(), business.timezone).toISOString();

  const count = (query: PromiseLike<{ count: number | null }>) => query.then((r) => r.count ?? 0);
  const [subscription, connection, sent, clicked, scheduled] = await Promise.all([
    supabase.from("subscriptions").select("status, trial_ends_at").single().then((r) => r.data),
    supabase.from("whatsapp_connections").select("status").maybeSingle().then((r) => r.data),
    count(
      supabase.from("messages").select("id", { count: "exact", head: true }).eq("status", "sent").eq("is_test", false).gte("sent_at", monthStart),
    ),
    count(
      supabase.from("messages").select("id", { count: "exact", head: true }).eq("is_test", false).gte("first_clicked_at", monthStart),
    ),
    count(
      supabase
        .from("messages")
        .select("id", { count: "exact", head: true })
        .in("status", ["scheduled", "waiting_connection", "paused_billing"]),
    ),
  ]);

  const limit = business.monthly_send_limit;
  const trialDaysLeft =
    subscription?.status === "trialing"
      ? Math.max(0, Math.ceil((Date.parse(subscription.trial_ends_at) - Date.now()) / MS_PER_DAY))
      : null;

  const cards = [
    { title: "Enviados no mês", value: `${sent} de ${limit}` },
    { title: "Cliques no link (mês)", value: `${clicked}${sent ? ` · ${Math.round((clicked / sent) * 100)}%` : ""}` },
    { title: "Na fila", value: String(scheduled) },
  ];

  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Olá, {business.name}</h1>
        {trialDaysLeft !== null ? (
          <p className="text-sm text-muted-foreground">
            Seu teste grátis termina em {trialDaysLeft} {trialDaysLeft === 1 ? "dia" : "dias"}.
          </p>
        ) : null}
      </div>

      {connection?.status !== "connected" ? (
        <Alert variant="destructive">
          WhatsApp: {connection ? CONNECTION_LABELS[connection.status] : "não configurado"}. Nenhum pedido é enviado até conectar.{" "}
          <Link href="/configuracoes" className="font-medium underline">
            Conectar agora
          </Link>
        </Alert>
      ) : null}
      {sent >= limit ? (
        <Alert variant="destructive">Limite de {limit} envios do mês atingido. Os envios voltam no dia 1º.</Alert>
      ) : sent >= limit * SEND_RULES.monthlyLimitWarningRatio ? (
        <Alert>Você já usou {sent} dos {limit} envios do mês.</Alert>
      ) : null}

      <div className="grid gap-4 sm:grid-cols-3">
        {cards.map((item) => (
          <Card key={item.title}>
            <CardHeader>
              <CardDescription>{item.title}</CardDescription>
              <CardTitle className="text-3xl">{item.value}</CardTitle>
            </CardHeader>
          </Card>
        ))}
      </div>
      <p className="text-sm text-muted-foreground">
        <Link href="/clientes" className="font-medium text-primary underline-offset-4 hover:underline">
          Registrar atendimento
        </Link>
      </p>
    </div>
  );
}
