"use client";

import { useFormState } from "react-dom";
import { PLANS, type Plan } from "@avalia/shared";
import { buyPackAction } from "@/app/(app)/planos/actions";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import type { FormState } from "@/lib/validation";

function brl(cents: number): string {
  return new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" }).format(cents / 100);
}

/**
 * Compra de pacote adicional (C4e): créditos avulsos do plano atual, válidos por 30 dias.
 * Pagamento por cartão de crédito, no link do provedor; os créditos entram quando o
 * pagamento é confirmado.
 */
export function BuyPackForm({ plan }: { plan: Plan }) {
  const [state, action] = useFormState<FormState, FormData>(buyPackAction, {});
  const pack = PLANS[plan].pack;
  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}
      <input type="hidden" name="plan" value={plan} />
      <p className="text-sm">
        Pacote do plano {PLANS[plan].label}: <strong>{pack.credits} mensagens por {brl(pack.priceCents)}</strong>,
        válidas por 30 dias — inclusive com a assinatura encerrada.
      </p>
      <SubmitButton pendingText="Abrindo o pagamento...">
        Comprar pacote — {pack.credits} mensagens por {brl(pack.priceCents)}
      </SubmitButton>
    </form>
  );
}
