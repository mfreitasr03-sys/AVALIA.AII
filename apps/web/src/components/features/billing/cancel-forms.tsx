"use client";

import { useFormState } from "react-dom";
import { requestCancelAction, revertCancelAction } from "@/app/(app)/planos/actions";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import type { FormState } from "@/lib/validation";

/** Pedido de cancelamento (C4b-2): a assinatura continua ativa até o fim do ciclo pago. */
export function RequestCancelForm() {
  const [state, action] = useFormState<FormState, FormData>(requestCancelAction, {});
  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}
      <SubmitButton variant="destructive" pendingText="Pedindo o cancelamento...">
        Pedir cancelamento
      </SubmitButton>
    </form>
  );
}

/** Reversão do pedido de cancelamento (C4b-2): a limpeza no provedor leva até 5 minutos. */
export function RevertCancelForm() {
  const [state, action] = useFormState<FormState, FormData>(revertCancelAction, {});
  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}
      <SubmitButton variant="outline" pendingText="Revertendo...">
        Reverter cancelamento
      </SubmitButton>
    </form>
  );
}
