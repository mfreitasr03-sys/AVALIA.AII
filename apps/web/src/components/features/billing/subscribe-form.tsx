"use client";

import { useFormState } from "react-dom";
import { PLANS, type Plan } from "@avalia/shared";
import { subscribeAction } from "@/app/(app)/planos/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import type { FormState } from "@/lib/validation";

function brl(cents: number): string {
  return new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" }).format(cents / 100);
}

/**
 * Assinatura (C4a): escolha do plano + dados do pagador. A forma de pagamento é cartão de
 * crédito (padrão decidido por Marlon) — o pagamento é feito no link do provedor. Os dados
 * do pagador (nome, CPF/CNPJ, e-mail) só vão ao Asaas: não são gravados nem registrados.
 */
export function SubscribeForm({ defaultPlan }: { defaultPlan?: Plan | null }) {
  const [state, action] = useFormState<FormState, FormData>(subscribeAction, {});
  const fe = state.fieldErrors ?? {};

  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}

      <fieldset>
        <legend className="mb-2 text-sm font-medium">Plano</legend>
        <div className="grid gap-3 sm:grid-cols-2">
          {(Object.keys(PLANS) as Plan[]).map((key) => {
            const plan = PLANS[key];
            return (
              <label
                key={key}
                className="flex cursor-pointer items-start gap-3 rounded-md border p-4 has-[:checked]:border-primary has-[:checked]:bg-primary/5"
              >
                <input
                  type="radio"
                  name="plan"
                  value={key}
                  defaultChecked={defaultPlan ? key === defaultPlan : key === "essencial"}
                  className="mt-1 h-4 w-4 accent-primary"
                />
                <span>
                  <span className="block font-medium">{plan.label}</span>
                  <span className="block text-sm text-muted-foreground">
                    {brl(plan.priceCents)}/mês · {plan.creditsPerCycle} mensagens por ciclo
                  </span>
                </span>
              </label>
            );
          })}
        </div>
        {fe.plan ? <p className="mt-2 text-sm text-destructive">{fe.plan}</p> : null}
      </fieldset>

      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="name" label="Nome do responsável" error={fe.name}>
          <Input id="name" name="name" autoComplete="name" placeholder="Quem paga a assinatura" aria-invalid={!!fe.name} />
        </Field>
        <Field id="document" label="CPF ou CNPJ" error={fe.document} hint="Só números ou com formatação — vai para o Asaas.">
          <Input id="document" name="document" inputMode="numeric" placeholder="000.000.000-00" aria-invalid={!!fe.document} />
        </Field>
      </div>
      <Field id="email" label="E-mail (opcional)" error={fe.email} hint="Para o comprovante do provedor.">
        <Input id="email" name="email" type="email" autoComplete="email" placeholder="voce@exemplo.com" aria-invalid={!!fe.email} />
      </Field>

      <p className="text-sm text-muted-foreground">
        Pagamento por <strong>cartão de crédito</strong>, no link do provedor. A assinatura só ativa quando o
        pagamento é confirmado.
      </p>
      <SubmitButton size="lg" pendingText="Abrindo o pagamento...">
        Assinar e ir para o pagamento
      </SubmitButton>
    </form>
  );
}
