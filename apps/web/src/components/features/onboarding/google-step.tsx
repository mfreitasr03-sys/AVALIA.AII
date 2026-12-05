"use client";

import { useFormState } from "react-dom";
import { saveGoogleStep } from "@/app/(app)/onboarding/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import type { FormState } from "@/lib/validation";

export function GoogleStep({ reviewUrl }: { reviewUrl: string }) {
  const [state, action] = useFormState<FormState, FormData>(saveGoogleStep, {});
  const fe = state.fieldErrors ?? {};

  return (
    <form action={action} className="space-y-5" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}

      <Alert>
        Abra o seu perfil no Google Maps, toque em <strong>Compartilhar</strong> e copie o link. Ou, no Perfil da
        Empresa, use <strong>Pedir avaliações</strong> e copie o link de lá.
      </Alert>

      <Field id="googleUrl" label="Link do seu perfil no Google" error={fe.googleUrl}>
        <Input
          id="googleUrl"
          name="googleUrl"
          type="url"
          inputMode="url"
          defaultValue={reviewUrl}
          placeholder="https://maps.app.goo.gl/..."
          required
          aria-invalid={!!fe.googleUrl}
        />
      </Field>

      <SubmitButton className="w-full">Continuar</SubmitButton>
    </form>
  );
}
