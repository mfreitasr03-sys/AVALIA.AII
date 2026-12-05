import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { BusinessStep } from "@/components/features/onboarding/business-step";
import { GoogleStep } from "@/components/features/onboarding/google-step";
import { StepProgress } from "@/components/features/onboarding/step-progress";
import { TemplateStep } from "@/components/features/onboarding/template-step";
import { WhatsappStep } from "@/components/features/onboarding/whatsapp-step";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { isOnboardingComplete, requireBusiness } from "@/lib/business";
import { ONBOARDING_SEGMENTS, ONBOARDING_STEPS, maxReachableStep, resolveStep } from "@/lib/onboarding";
import { createClient } from "@/lib/supabase/server";

export const metadata: Metadata = { title: "Primeiros passos" };

const DESCRIPTIONS: Record<number, string> = {
  1: "Conte para a gente sobre o seu negócio.",
  2: "É para este link que seus clientes vão para deixar a avaliação.",
  3: "Escolhemos um texto pronto para o seu tipo de negócio. Ajuste se quiser.",
  4: "Conecte o WhatsApp do negócio para os pedidos saírem do seu número.",
};

/** Nome criado pelo trigger de signup; não deve aparecer pré-preenchido. */
const PLACEHOLDER_NAME = "Meu negócio";

export default async function OnboardingPage({ searchParams }: { searchParams: { passo?: string } }) {
  const { business } = await requireBusiness();
  if (isOnboardingComplete(business)) redirect("/dashboard");

  const current = resolveStep(searchParams.passo, business.onboarding_step);
  const maxReachable = maxReachableStep(business.onboarding_step);
  const supabase = createClient();

  let content: React.ReactNode;
  if (current === 1) {
    content = (
      <BusinessStep
        name={business.name === PLACEHOLDER_NAME ? "" : business.name}
        segment={(ONBOARDING_SEGMENTS as readonly string[]).includes(business.segment) ? business.segment : ""}
        phone={business.phone_e164 ?? ""}
      />
    );
  } else if (current === 2) {
    content = <GoogleStep reviewUrl={business.review_url ?? ""} />;
  } else if (current === 3) {
    // Template próprio do negócio, se já salvo; senão, o preset global do tipo escolhido.
    const { data: own } = await supabase
      .from("templates")
      .select("body")
      .eq("business_id", business.id)
      .eq("is_active", true)
      .maybeSingle();
    let body = own?.body;
    if (!body) {
      const { data: preset } = await supabase
        .from("templates")
        .select("body")
        .is("business_id", null)
        .eq("segment", business.segment)
        .limit(1)
        .maybeSingle();
      body = preset?.body ?? "";
    }
    content = <TemplateStep initialBody={body} businessName={business.name} />;
  } else {
    const { data: connection } = await supabase.from("whatsapp_connections").select("instance_id").maybeSingle();
    content = <WhatsappStep instanceId={connection?.instance_id ?? ""} />;
  }

  const title = ONBOARDING_STEPS[current - 1]?.title ?? "";

  return (
    <div className="mx-auto max-w-lg space-y-6">
      <StepProgress current={current} maxReachable={maxReachable} />
      <Card>
        <CardHeader>
          <CardTitle>{title}</CardTitle>
          <CardDescription>{DESCRIPTIONS[current]}</CardDescription>
        </CardHeader>
        <CardContent>{content}</CardContent>
      </Card>
    </div>
  );
}
