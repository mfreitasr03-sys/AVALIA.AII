"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { PLANS } from "@avalia/shared";
import { z } from "zod";
import { requireReadyBusiness } from "@/lib/business";
import { getBillingProvider } from "@/lib/billing";
import { abandonPendingCheckout } from "@/lib/billing/abandon-checkout";
import { requestCancellation, revertCancellation } from "@/lib/billing/cancel-subscription";
import { purchasePack } from "@/lib/billing/pack-purchase";
import { requestPlanChange, revertPlanChange } from "@/lib/billing/plan-change";
import { payerSchema, startSubscription } from "@/lib/billing/subscribe";
import { createAdminClient } from "@/lib/supabase/admin";
import { fieldErrorsFrom, formDataToObject, type FormState } from "@/lib/validation";

const GENERIC_ERROR = "Não foi possível concluir agora. Tente de novo em instantes.";
const RETRY_ERROR = "Não foi possível concluir agora. Tente de novo em instantes — nada foi cobrado duas vezes.";

const planSchema = z.enum(["essencial", "profissional"]);

function shortDate(iso: string): string {
  return new Intl.DateTimeFormat("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short" }).format(
    new Date(iso.length === 10 ? `${iso}T12:00:00Z` : iso),
  );
}

// ---------------------------------------------------------------------------
// Assinar (C4a) — forma de pagamento padrão decidida por Marlon: cartão de crédito.
// O pagamento é feito no link do provedor (checkout do Asaas); a assinatura só ativa
// quando o pagamento é confirmado (webhook → C3).
// ---------------------------------------------------------------------------
export async function subscribeAction(_prev: FormState, formData: FormData): Promise<FormState> {
  const raw = formDataToObject(formData);
  const plan = planSchema.safeParse(raw.plan);
  if (!plan.success) return { fieldErrors: { plan: "Escolha um plano." } };
  const payer = payerSchema.safeParse(raw);
  if (!payer.success) return { fieldErrors: fieldErrorsFrom(payer.error) };

  const { business } = await requireReadyBusiness();
  const result = await startSubscription(createAdminClient(), () => getBillingProvider(), {
    businessId: business.id,
    plan: plan.data,
    method: "card",
    payer: payer.data,
  });
  switch (result.status) {
    case "checkout":
      redirect(result.checkoutUrl);
    case "awaiting_charge":
      revalidatePath("/planos");
      return {
        success:
          "Assinatura criada no provedor. A primeira cobrança ainda não apareceu — volte em instantes para concluir o pagamento.",
      };
    case "in_progress":
      return { error: "Outra execução deste checkout está em andamento. Aguarde e tente de novo." };
    case "unconfirmed":
      return {
        error:
          "A criação no provedor não foi confirmada. Tente de novo — nenhuma cobrança duplicada será criada.",
      };
    case "retry":
      return { error: RETRY_ERROR };
    case "conflict":
      return { error: "Os dados no provedor divergem dos registrados. Fale com o suporte." };
    case "refused":
      if (result.reason === "already_subscribed") return { error: "Você já tem uma assinatura ativa." };
      if (result.reason === "plan_mismatch") {
        return {
          error:
            "Você tem um checkout em andamento para outro plano. Conclua ou descarte o checkout atual antes de assinar outro plano.",
        };
      }
      if (result.reason === "previous_open") {
        return {
          error:
            "Você tem um checkout não concluído. Conclua ou descarte o checkout atual antes de começar outro.",
        };
      }
      if (result.reason === "provider_conflict") {
        return { error: "Os dados no provedor divergem dos registrados. Fale com o suporte." };
      }
      return { error: GENERIC_ERROR };
  }
}

// ---------------------------------------------------------------------------
// Troca de plano (C4b-1) — vale no próximo ciclo, sem cobrança proporcional.
// Upgrade exige confirmação explícita. Cartão é recusado pelo serviço
// (card_not_supported): alterar o valor exige a tokenização, ainda não validada no sandbox.
// ---------------------------------------------------------------------------
const changePlanSchema = z.object({
  plan: planSchema,
  confirmUpgrade: z
    .enum(["on"])
    .optional()
    .transform((v) => v === "on"),
});

export async function changePlanAction(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = changePlanSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };
  const { plan, confirmUpgrade } = parsed.data;

  const { business } = await requireReadyBusiness();
  const result = await requestPlanChange(createAdminClient(), () => getBillingProvider(), {
    businessId: business.id,
    plan,
    confirmUpgrade,
  });
  if (result.status === "retry") return { error: RETRY_ERROR };
  if (result.status === "refused") {
    switch (result.reason) {
      case "card_not_supported":
        return {
          error:
            "A troca de plano ainda não funciona para assinaturas no cartão: alterar o valor exige a tokenização, ainda não validada no sandbox. Sua assinatura continua no plano atual.",
        };
      case "same_plan":
        return { error: `Você já está no plano ${PLANS[plan].label}.` };
      case "not_active":
        return { error: "Só é possível trocar de plano com a assinatura ativa." };
      case "cancel_requested":
        return { error: "Você pediu o cancelamento. Reverta o cancelamento para trocar de plano." };
      case "not_linked":
        return {
          error:
            "Sua assinatura não está vinculada ao provedor. Veja o aviso de checkout em andamento acima.",
        };
      case "pending_plan_conflict":
        return {
          error:
            "Já há um plano aguardando (checkout ou troca em andamento). Conclua ou descarte antes de pedir outra troca.",
        };
      case "change_pending":
        return { error: "Já há uma troca de plano em andamento." };
      case "confirmation_required":
        return { error: "Upgrade precisa de confirmação: marque a confirmação no formulário." };
      default:
        return { error: GENERIC_ERROR };
    }
  }

  revalidatePath("/planos");
  const label = PLANS[plan].label;
  if (result.sync === "done") {
    return { success: `Troca para o plano ${label} agendada para o próximo ciclo. O novo plano passa a valer quando o pagamento correspondente for confirmado.` };
  }
  if (result.sync === "failed") {
    return { error: "O provedor recusou a troca de plano. Tente de novo mais tarde ou fale com o suporte." };
  }
  if (result.sync === "in_progress") {
    return { success: `Troca para o plano ${label} em sincronização com o provedor. Volte em instantes para conferir.` };
  }
  if (result.sync === "quarantine") {
    return { error: "A troca está em quarentena após uma reversão anterior. Tente de novo após 1 hora." };
  }
  if (result.sync === "nothing") {
    return { success: `Troca para o plano ${label} registrada. Nada mais a sincronizar agora.` };
  }
  return {
    success: `Pedido de troca para o plano ${label} registrado. A sincronização com o provedor está pendente e será retomada automaticamente.`,
  };
}

export async function revertPlanChangeAction(_prev: FormState, formData: FormData): Promise<FormState> {
  const raw = formDataToObject(formData);
  if (!raw.changeId) return { error: GENERIC_ERROR };
  const { business } = await requireReadyBusiness();
  const result = await revertPlanChange(createAdminClient(), () => getBillingProvider(), {
    businessId: business.id,
    changeId: raw.changeId,
  });
  if (result.status === "retry") return { error: RETRY_ERROR };
  if (result.status === "refused") {
    switch (result.reason) {
      case "new_value_paid":
        return { error: "Uma cobrança com o novo valor já foi paga — a troca não pode mais ser revertida." };
      case "already_applied":
        return { error: "A troca já foi aplicada." };
      case "not_open":
        return { error: "Não há troca em andamento para reverter." };
      case "in_progress":
        return { error: "Outra sincronização está em andamento. Aguarde e tente de novo." };
    }
  }
  revalidatePath("/planos");
  if (result.sync === "done") return { success: "Troca revertida. O plano atual continua valendo." };
  return {
    success:
      "Reversão pedida. A sincronização com o provedor está pendente e será retomada automaticamente.",
  };
}

// ---------------------------------------------------------------------------
// Compra de pacote (C4e) — créditos avulsos do plano atual, válidos por 30 dias.
// Forma de pagamento: cartão de crédito (padrão decidido). O pagamento é feito no link
// do provedor; os créditos entram quando o pagamento é confirmado (webhook → C3).
// ---------------------------------------------------------------------------
export async function buyPackAction(_prev: FormState, formData: FormData): Promise<FormState> {
  const plan = planSchema.safeParse(formDataToObject(formData).plan);
  if (!plan.success) return { fieldErrors: { plan: "Escolha um plano." } };
  const { business } = await requireReadyBusiness();
  const result = await purchasePack(createAdminClient(), () => getBillingProvider(), {
    businessId: business.id,
    plan: plan.data,
    method: "card",
  });
  switch (result.status) {
    case "charged":
      if (result.checkoutUrl) redirect(result.checkoutUrl);
      revalidatePath("/planos");
      return { success: "Pacote cobrado. Os créditos entram quando o pagamento for confirmado." };
    case "in_progress":
      return { error: "Outra execução desta compra está em andamento. Aguarde e tente de novo." };
    case "unconfirmed":
      return {
        error:
          "A cobrança no provedor não foi confirmada. Tente de novo — nenhuma cobrança duplicada será criada.",
      };
    case "retry":
      return { error: RETRY_ERROR };
    case "conflict":
      return { error: "Os dados no provedor divergem dos registrados. Fale com o suporte." };
    case "refused":
      if (result.reason === "no_customer") {
        return { error: "Você ainda não tem cliente no provedor. Assine um plano primeiro." };
      }
      if (result.reason === "plan_mismatch") {
        return { error: "O pacote precisa ser do plano atual da assinatura." };
      }
      return { error: GENERIC_ERROR };
  }
}

// ---------------------------------------------------------------------------
// Cancelamento (C4b-2 pedido/reversão local + C4b-3 efetivação no provedor pelo job).
// ---------------------------------------------------------------------------
export async function requestCancelAction(): Promise<FormState> {
  const { business } = await requireReadyBusiness();
  const result = await requestCancellation(createAdminClient(), { businessId: business.id });
  if (result.status === "retry") return { error: RETRY_ERROR };
  if (result.status === "refused") {
    switch (result.reason) {
      case "not_active":
        return { error: "Só é possível cancelar com a assinatura ativa ou com pagamento pendente." };
      case "not_linked":
        return { error: "Sua assinatura não está vinculada ao provedor." };
      default:
        return { error: GENERIC_ERROR };
    }
  }
  revalidatePath("/planos");
  if (result.status === "duplicate") {
    return { success: `O cancelamento já estava pedido (vale até ${shortDate(result.cancelAt)}).` };
  }
  return {
    success: `Cancelamento pedido. Sua assinatura continua ativa até ${shortDate(result.cancelAt)} e o envio continua até lá. O provedor será avisado em até 5 minutos.`,
  };
}

export async function revertCancelAction(): Promise<FormState> {
  const { business } = await requireReadyBusiness();
  const result = await revertCancellation(createAdminClient(), { businessId: business.id });
  if (result.status === "retry") return { error: RETRY_ERROR };
  if (result.status === "refused") {
    switch (result.reason) {
      case "effectuation_in_progress":
        return {
          error:
            "A efetivação do cancelamento está em andamento (até 120 segundos). Aguarde e tente de novo.",
        };
      case "not_requested":
        return { error: "Não há pedido de cancelamento para reverter." };
      case "already_canceled":
        return { error: "A assinatura já foi cancelada. Para voltar, assine novamente." };
      default:
        return { error: GENERIC_ERROR };
    }
  }
  revalidatePath("/planos");
  return {
    success:
      "Cancelamento revertido. Sua assinatura continua normalmente. A limpeza no provedor leva até 5 minutos.",
  };
}

// ---------------------------------------------------------------------------
// Descarte do checkout não concluído (M1 da auditoria E5.1). Encerra a linha `pending`
// quando o checkout está comprovadamente abandonado. NÃO restaura a troca de plano
// (o vínculo volta só no próximo pagamento mensal — a tela diz isso).
// ---------------------------------------------------------------------------
export async function abandonCheckoutAction(): Promise<FormState> {
  const { business } = await requireReadyBusiness();
  const result = await abandonPendingCheckout(createAdminClient(), { businessId: business.id });
  if (result.status === "retry") return { error: RETRY_ERROR };
  if (result.status === "refused") {
    switch (result.reason) {
      case "in_progress":
        return { error: "O checkout está em andamento agora. Aguarde concluir ou tente de novo em instantes." };
      case "too_recent":
        return {
          error:
            "O checkout foi iniciado há menos de 1 hora. Aguarde — uma cobrança pode ainda estar sendo criada no provedor.",
        };
      case "not_open":
        return { error: "Não há checkout em andamento." };
      default:
        return { error: GENERIC_ERROR };
    }
  }
  revalidatePath("/planos");
  return {
    success:
      "Checkout descartado. Você pode assinar novamente quando quiser. Atenção: a troca de plano continua indisponível até o próximo pagamento mensal confirmar a assinatura antiga — é o comportamento esperado após o descarte.",
  };
}
