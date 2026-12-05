import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { SEND_RULES } from "@anota/shared";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { isOnboardingComplete, requireBusiness } from "@/lib/business";
import { createClient } from "@/lib/supabase/server";

export const metadata: Metadata = { title: "Painel" };

const MS_PER_DAY = 86_400_000;

export default async function DashboardPage() {
  const { business } = await requireBusiness();
  if (!isOnboardingComplete(business)) redirect("/onboarding");

  const supabase = createClient();
  const { data: subscription } = await supabase.from("subscriptions").select("status, trial_ends_at").single();
  const trialDaysLeft =
    subscription?.status === "trialing"
      ? Math.max(0, Math.ceil((Date.parse(subscription.trial_ends_at) - Date.now()) / MS_PER_DAY))
      : null;

  const placeholders = [
    { title: "Mensagens enviadas", value: `0 de ${SEND_RULES.monthlySendLimit}` },
    { title: "Cliques no link", value: "0" },
    { title: "Avaliações novas", value: "—" },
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
      <div className="grid gap-4 sm:grid-cols-3">
        {placeholders.map((item) => (
          <Card key={item.title}>
            <CardHeader className="pb-2">
              <CardDescription>{item.title}</CardDescription>
              <CardTitle className="text-3xl">{item.value}</CardTitle>
            </CardHeader>
          </Card>
        ))}
      </div>
      <Card>
        <CardContent className="py-10 text-center text-sm text-muted-foreground">
          O painel com dados reais chega no próximo incremento.
        </CardContent>
      </Card>
    </div>
  );
}
