import type { Metadata } from "next";
import { LEGACY_PLANS, PLANS, type PaymentStatus, type Plan } from "@avalia/shared";
import { AbandonCheckoutForm } from "@/components/features/billing/abandon-checkout-form";
import { BuyPackForm } from "@/components/features/billing/buy-pack-form";
import { RevertCancelForm, RequestCancelForm } from "@/components/features/billing/cancel-forms";
import { PlanChangeForm } from "@/components/features/billing/plan-change-form";
import { RevertPlanChangeForm } from "@/components/features/billing/revert-plan-change-form";
import { SubscribeForm } from "@/components/features/billing/subscribe-form";
import { Alert } from "@/components/ui/alert";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { requireReadyBusiness } from "@/lib/business";
import { currentPlan, getBillingSummary } from "@/lib/billing/plan-summary";
import { createAdminClient } from "@/lib/supabase/admin";

export const metadata: Metadata = { title: "Planos e assinatura" };

const STATUS_LABEL: Record<string, string> = {
  trialing: "Em teste",
  active: "Ativa",
  past_due: "Pagamento pendente",
  expired: "Expirada",
  canceled: "Cancelada",
};

const PAYMENT_STATUS_LABEL: Record<PaymentStatus, string> = {
  pending: "Pendente",
  overdue: "Vencida",
  paid: "Paga",
  failed: "Falhou",
  refunded: "Estornada",
  canceled: "Cancelada",
};

const MS_PER_DAY = 86_400_000;

function brl(cents: number): string {
  return new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" }).format(cents / 100);
}

export default async function PlanosPage() {
  const { business } = await requireReadyBusiness();
  const summary = await getBillingSummary(createAdminClient(), business.id);
  const sub = summary.subscription;
  const plan = currentPlan(summary);
  const dateFmt = new Intl.DateTimeFormat("pt-BR", { timeZone: business.timezone, dateStyle: "short" });
  const fmtDate = (iso: string) =>
    dateFmt.format(new Date(iso.length === 10 ? `${iso}T12:00:00Z` : iso));
  const trialDaysLeft =
    sub?.status === "trialing"
      ? Math.max(0, Math.ceil((Date.parse(sub.trial_ends_at) - Date.now()) / MS_PER_DAY))
      : null;
  const planLabel =
    sub?.plan && sub.plan in PLANS
      ? PLANS[sub.plan as Plan].label
      : sub?.plan && sub.plan in LEGACY_PLANS
        ? `${LEGACY_PLANS[sub.plan as keyof typeof LEGACY_PLANS].label} (antigo, fora de venda)`
        : null;
  const canSubscribe = !sub || sub.status === "trialing" || sub.status === "expired" || sub.status === "canceled";
  const canChangePlan =
    sub?.status === "active" || sub?.status === "past_due";
  const cancelRequested = sub?.cancel_requested_at != null;

  return (
    <div className="space-y-6">
      <h1 className="text-2xl font-semibold">Planos e assinatura</h1>

      <Card>
        <CardHeader>
          <CardTitle>Sua assinatura</CardTitle>
          <CardDescription>
            {sub ? STATUS_LABEL[sub.status] ?? sub.status : "Sem assinatura"}
            {planLabel ? ` · Plano ${planLabel}` : ""}
          </CardDescription>
        </CardHeader>
        <CardContent className="space-y-2 text-sm">
          <p>
            <strong>{summary.credits}</strong> créditos disponíveis
            {business.monthly_send_limit ? ` · limite mensal de envios: ${business.monthly_send_limit}` : ""}
          </p>
          {summary.activePacks.length > 0 ? (
            <p>
              Pacotes ativos:{" "}
              {summary.activePacks
                .map((p) => `${p.remaining} créditos até ${fmtDate(p.expiresAt)}`)
                .join(" · ")}
            </p>
          ) : null}
          {trialDaysLeft !== null ? (
            <p>
              Seu teste grátis termina em {trialDaysLeft} {trialDaysLeft === 1 ? "dia" : "dias"}.
            </p>
          ) : null}
          {sub?.current_period_end && (sub.status === "active" || sub.status === "past_due") ? (
            <p>Ciclo atual até {fmtDate(sub.current_period_end)}.</p>
          ) : null}
          {sub?.status === "past_due" && sub.grace_until ? (
            <p>Pagamento pendente — tolerância até {fmtDate(sub.grace_until)}.</p>
          ) : null}
          {cancelRequested && sub.cancel_at ? (
            <p>
              Cancelamento pedido — a assinatura continua ativa até {fmtDate(sub.cancel_at)}.{" "}
              {sub.cancel_provider_confirmed_at
                ? "A efetivação no provedor já foi confirmada."
                : "O provedor será avisado em até 5 minutos."}
            </p>
          ) : null}
        </CardContent>
      </Card>

      {summary.pendingCheckout ? (
        <Alert variant="destructive">
          <p className="font-medium">Checkout não concluído</p>
          <p>
            Você começou uma assinatura do plano {PLANS[summary.pendingCheckout.plan].label} em{" "}
            {fmtDate(summary.pendingCheckout.created_at)} e não concluiu o pagamento.
          </p>
          {sub?.status === "active" ? (
            <p className="mt-2">
              Enquanto isso, sua assinatura antiga foi reativada pelo pagamento tardio. Concluir este checkout
              criaria uma segunda assinatura no provedor — e as duas poderiam ser cobradas. A troca de plano
              fica indisponível até o próximo pagamento mensal confirmar a assinatura antiga. Descartar o
              checkout libera uma nova assinatura quando a atual expirar.
            </p>
          ) : (
            <p className="mt-2">
              Continue abaixo com o mesmo plano, ou descarte o checkout para começar outro.
            </p>
          )}
          <div className="mt-3">
            <AbandonCheckoutForm />
          </div>
        </Alert>
      ) : null}

      {canSubscribe ? (
        <Card>
          <CardHeader>
            <CardTitle>{summary.pendingCheckout ? "Continuar assinatura" : "Assinar"}</CardTitle>
            <CardDescription>
              Pagamento por cartão de crédito, no link do provedor. A assinatura só ativa quando o pagamento é
              confirmado.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <SubscribeForm defaultPlan={summary.pendingCheckout?.plan ?? plan} />
          </CardContent>
        </Card>
      ) : null}

      {canChangePlan && plan && plan in PLANS ? (
        <Card>
          <CardHeader>
            <CardTitle>Trocar de plano</CardTitle>
            <CardDescription>Vale no próximo ciclo, sem cobrança proporcional.</CardDescription>
          </CardHeader>
          <CardContent>
            {cancelRequested ? (
              <p className="text-sm text-muted-foreground">
                Você pediu o cancelamento. Reverta o cancelamento abaixo para trocar de plano.
              </p>
            ) : summary.openPlanChange ? (
              <div className="space-y-4">
                <p className="text-sm">
                  Troca em andamento:{" "}
                  <strong>
                    {PLANS[summary.openPlanChange.from_plan].label} →{" "}
                    {PLANS[summary.openPlanChange.to_plan].label}
                  </strong>{" "}
                  ({summary.openPlanChange.status === "reverting" ? "revertendo" : "pedida em " + fmtDate(summary.openPlanChange.created_at)}
                  {summary.openPlanChange.sync_state !== "done"
                    ? ` · sincronização ${summary.openPlanChange.sync_state}`
                    : ""}
                  {summary.openPlanChange.last_sync_error
                    ? ` · ${summary.openPlanChange.last_sync_error}`
                    : ""}
                  ).
                </p>
                <RevertPlanChangeForm changeId={summary.openPlanChange.id} />
              </div>
            ) : (
              <PlanChangeForm currentPlan={plan} />
            )}
          </CardContent>
        </Card>
      ) : null}
      {canChangePlan && plan && !(plan in PLANS) ? (
        <Card>
          <CardHeader>
            <CardTitle>Trocar de plano</CardTitle>
          </CardHeader>
          <CardContent>
            <p className="text-sm text-muted-foreground">
              Seu plano é antigo e está fora de venda. Para trocar de plano, cancele a assinatura atual e
              assine um dos planos à venda.
            </p>
          </CardContent>
        </Card>
      ) : null}

      {sub?.provider_customer_id && plan && plan in PLANS ? (
        <Card>
          <CardHeader>
            <CardTitle>Pacote adicional</CardTitle>
            <CardDescription>Créditos avulsos do seu plano, válidos por 30 dias.</CardDescription>
          </CardHeader>
          <CardContent>
            {summary.openPackPurchase ? (
              <p className="text-sm">
                Compra de pacote em andamento ({summary.openPackPurchase.credits} mensagens, pedida em{" "}
                {fmtDate(summary.openPackPurchase.created_at)}). Os créditos entram quando o pagamento for
                confirmado. Para uma nova compra, aguarde concluir ou fale com o suporte.
              </p>
            ) : (
              <BuyPackForm plan={plan} />
            )}
          </CardContent>
        </Card>
      ) : null}

      {canChangePlan ? (
        <Card>
          <CardHeader>
            <CardTitle>Cancelamento</CardTitle>
            <CardDescription>
              A assinatura continua ativa até o fim do ciclo pago e o envio continua até lá.
            </CardDescription>
          </CardHeader>
          <CardContent>
            {cancelRequested ? <RevertCancelForm /> : <RequestCancelForm />}
          </CardContent>
        </Card>
      ) : null}

      {summary.recentPayments.length > 0 ? (
        <Card>
          <CardHeader>
            <CardTitle>Últimas cobranças</CardTitle>
          </CardHeader>
          <CardContent>
            <ul className="space-y-2 text-sm">
              {summary.recentPayments.map((p) => (
                <li key={p.id} className="flex flex-wrap items-baseline justify-between gap-2">
                  <span>
                    {p.kind === "pack" ? "Pacote" : "Assinatura"} · {brl(p.amount_cents)}
                    {p.period_start && p.period_end
                      ? ` · ciclo ${fmtDate(p.period_start)}–${fmtDate(p.period_end)}`
                      : ""}
                  </span>
                  <span className="text-muted-foreground">{PAYMENT_STATUS_LABEL[p.status]}</span>
                </li>
              ))}
            </ul>
          </CardContent>
        </Card>
      ) : null}
    </div>
  );
}
