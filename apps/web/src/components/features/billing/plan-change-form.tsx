"use client";

import { useFormState } from "react-dom";
import { PLANS, type Plan } from "@avalia/shared";
import { changePlanAction } from "@/app/(app)/planos/actions";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import type { FormState } from "@/lib/validation";

function brl(cents: number): string {
  return new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" }).format(cents / 100);
}

/**
 * Troca de plano (C4b-1): vale no próximo ciclo, sem cobrança proporcional. Upgrade exige
 * confirmação explícita. Assinaturas no cartão são recusadas pelo serviço
 * (card_not_supported) até a tokenização ser validada no sandbox — a tela avisa antes.
 */
export function PlanChangeForm({ currentPlan }: { currentPlan: Plan }) {
  const [state, action] = useFormState<FormState, FormData>(changePlanAction, {});
  const target: Plan = currentPlan === "essencial" ? "profissional" : "essencial";
  const isUpgrade = PLANS[target].priceCents > PLANS[currentPlan].priceCents;

  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}

      <input type="hidden" name="plan" value={target} />
      <p className="text-sm">
        Trocar para <strong>{PLANS[target].label}</strong> — {brl(PLANS[target].priceCents)}/mês ·{" "}
        {PLANS[target].creditsPerCycle} mensagens por ciclo. Vale no próximo ciclo, sem cobrança proporcional; o
        novo plano passa a valer quando o pagamento correspondente for confirmado.
      </p>
      {isUpgrade ? (
        <label className="flex items-start gap-3 text-sm">
          <input type="checkbox" name="confirmUpgrade" className="mt-0.5 h-4 w-4 accent-primary" />
          <span>Confirmo a troca para um plano mais caro (vale no próximo ciclo).</span>
        </label>
      ) : null}
      <p className="text-sm text-muted-foreground">
        A troca de plano ainda não funciona para assinaturas no cartão — alterar o valor exige a tokenização,
        ainda não validada no sandbox. Assinaturas no Pix ou boleto trocam normalmente.
      </p>
      <SubmitButton pendingText="Pedindo a troca...">Pedir troca para {PLANS[target].label}</SubmitButton>
    </form>
  );
}
