import "server-only";
// Resumo de cobrança para a tela /planos (E9): tudo o que a tela precisa exibir, lido de uma
// vez com o client admin (service_role) depois da sessão validada — as tabelas de cobrança
// (billing_subscriptions, subscription_plan_changes, pack_purchases, ops) não têm policies
// para o dono por desenho (só service_role); as leituras são sempre filtradas por business_id.
//
// O saldo de créditos é o da função `available_credits` (mesma elegibilidade por tipo de
// `reserve_credit`); os pacotes ativos são as concessões `pack` vigentes, para mostrar a
// validade de cada um. As filtragens por estado são feitas em TS (as linhas por negócio são
// poucas) para não depender de operadores do PostgREST além de eq/order/limit.

import type { Plan } from "@avalia/shared";
import { PLANS } from "@avalia/shared";
import type { AdminClient } from "@/lib/supabase/admin";
import type { Database } from "@/types/database";

type SubscriptionRow = Database["public"]["Tables"]["subscriptions"]["Row"];
type BillingRow = Database["public"]["Tables"]["billing_subscriptions"]["Row"];
type PlanChangeRow = Database["public"]["Tables"]["subscription_plan_changes"]["Row"];
type PackPurchaseRow = Database["public"]["Tables"]["pack_purchases"]["Row"];
type PaymentRow = Database["public"]["Tables"]["payments"]["Row"];
type GrantRow = Database["public"]["Tables"]["credit_grants"]["Row"];

export type BillingSummary = {
  subscription: SubscriptionRow | null;
  /** Saldo utilizável agora (available_credits — mesma elegibilidade do reserve_credit). */
  credits: number;
  /** Concessões de pacote vigentes, com saldo e validade (PACK_VALIDITY_DAYS). */
  activePacks: { remaining: number; expiresAt: string }[];
  /** Linha aberta do histórico (checkout em voo) — null quando não há. */
  pendingCheckout: BillingRow | null;
  /** Troca de plano aberta (requested/synced/reverting) — null quando não há. */
  openPlanChange: PlanChangeRow | null;
  /** Compra de pacote pendente — null quando não há. */
  openPackPurchase: PackPurchaseRow | null;
  /** Últimas cobranças, as mais recentes primeiro. */
  recentPayments: PaymentRow[];
};

export async function getBillingSummary(
  admin: AdminClient,
  businessId: string,
): Promise<BillingSummary> {
  const [subRes, creditsRes, grantsRes, billingRes, changesRes, packsRes, paymentsRes] =
    await Promise.all([
      admin
        .from("subscriptions")
        .select(
          "id, business_id, status, plan, trial_ends_at, current_period_start, current_period_end, grace_until, pending_plan, billing_provider, provider_customer_id, provider_subscription_id, canceled_at, cancel_requested_at, cancel_at, cancel_provider_confirmed_at, cancel_effectuate_locked_until, cancel_effectuate_token, updated_at",
        )
        .eq("business_id", businessId)
        .maybeSingle(),
      admin.rpc("available_credits", { p_business_id: businessId }),
      admin
        .from("credit_grants")
        .select("source, remaining, valid_from, expires_at")
        .eq("business_id", businessId),
      admin
        .from("billing_subscriptions")
        .select("*")
        .eq("business_id", businessId)
        .order("created_at", { ascending: false }),
      admin
        .from("subscription_plan_changes")
        .select("*")
        .eq("business_id", businessId)
        .order("created_at", { ascending: false }),
      admin
        .from("pack_purchases")
        .select("*")
        .eq("business_id", businessId)
        .order("created_at", { ascending: false }),
      admin
        .from("payments")
        .select("*")
        .eq("business_id", businessId)
        .order("created_at", { ascending: false })
        .limit(5),
    ]);
  const firstError = [subRes, creditsRes, grantsRes, billingRes, changesRes, packsRes, paymentsRes].find(
    (r) => r.error,
  );
  if (firstError?.error) {
    throw new Error(`Falha ao ler a cobrança: ${firstError.error.code ?? "erro"}`);
  }

  const now = Date.now();
  const grants = (grantsRes.data ?? []) as Pick<GrantRow, "source" | "remaining" | "valid_from" | "expires_at">[];
  const activePacks = grants
    .filter(
      (g) =>
        g.source === "pack" &&
        g.remaining > 0 &&
        Date.parse(g.valid_from) <= now &&
        Date.parse(g.expires_at) > now,
    )
    .map((g) => ({ remaining: g.remaining, expiresAt: g.expires_at }));

  const billingRows = (billingRes.data ?? []) as BillingRow[];
  const changes = (changesRes.data ?? []) as PlanChangeRow[];
  const packs = (packsRes.data ?? []) as PackPurchaseRow[];

  return {
    subscription: (subRes.data ?? null) as SubscriptionRow | null,
    credits: creditsRes.data ?? 0,
    activePacks,
    pendingCheckout: billingRows.find((r) => r.status === "pending") ?? null,
    openPlanChange:
      changes.find((c) => c.status === "requested" || c.status === "synced" || c.status === "reverting") ?? null,
    openPackPurchase: packs.find((p) => p.status === "pending") ?? null,
    recentPayments: (paymentsRes.data ?? []) as PaymentRow[],
  };
}

/** O plano atual da assinatura (ou o do checkout em voo, quando ainda não há assinatura). */
export function currentPlan(summary: BillingSummary): Plan | null {
  const plan = summary.subscription?.plan;
  if (plan && plan in PLANS) return plan as Plan;
  return summary.pendingCheckout?.plan ?? null;
}
