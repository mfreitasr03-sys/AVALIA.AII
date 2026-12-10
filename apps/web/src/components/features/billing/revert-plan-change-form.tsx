"use client";

import { useFormState } from "react-dom";
import { revertPlanChangeAction } from "@/app/(app)/planos/actions";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import type { FormState } from "@/lib/validation";

/** Reversão da troca de plano em andamento (C4b-1): só enquanto nenhuma cobrança com o novo valor foi paga. */
export function RevertPlanChangeForm({ changeId }: { changeId: string }) {
  const [state, action] = useFormState<FormState, FormData>(revertPlanChangeAction, {});
  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}
      <input type="hidden" name="changeId" value={changeId} />
      <SubmitButton variant="outline" pendingText="Revertendo...">
        Reverter troca
      </SubmitButton>
    </form>
  );
}
