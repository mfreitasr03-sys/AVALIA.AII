"use client";

import { useFormState } from "react-dom";
import { abandonCheckoutAction } from "@/app/(app)/planos/actions";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import type { FormState } from "@/lib/validation";

/**
 * Descarte do checkout não concluído (M1 da auditoria E5.1): encerra a linha `pending`
 * quando o checkout está comprovadamente abandonado. Não restaura a troca de plano —
 * o vínculo volta só no próximo pagamento mensal.
 */
export function AbandonCheckoutForm() {
  const [state, action] = useFormState<FormState, FormData>(abandonCheckoutAction, {});
  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}
      <SubmitButton variant="outline" pendingText="Descartando...">
        Descartar checkout
      </SubmitButton>
    </form>
  );
}
