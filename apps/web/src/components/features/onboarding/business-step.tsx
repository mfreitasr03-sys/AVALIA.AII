"use client";

import { useFormState } from "react-dom";
import { saveBusinessStep } from "@/app/(app)/onboarding/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import { ONBOARDING_SEGMENTS, SEGMENT_LABELS } from "@/lib/onboarding";
import type { FormState } from "@/lib/validation";

type Props = { name: string; segment: string; phone: string };

export function BusinessStep({ name, segment, phone }: Props) {
  const [state, action] = useFormState<FormState, FormData>(saveBusinessStep, {});
  const fe = state.fieldErrors ?? {};

  return (
    <form action={action} className="space-y-5" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}

      <Field id="name" label="Nome do negócio" error={fe.name} hint="Como aparece para os seus clientes.">
        <Input id="name" name="name" defaultValue={name} placeholder="Ex.: Salão da Ana" required aria-invalid={!!fe.name} />
      </Field>

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium">Tipo do negócio</legend>
        <div className="grid gap-2">
          {ONBOARDING_SEGMENTS.map((value) => (
            <label
              key={value}
              className="flex cursor-pointer items-center gap-3 rounded-md border px-3 py-3 text-sm has-[:checked]:border-primary has-[:checked]:bg-primary/5"
            >
              <input
                type="radio"
                name="segment"
                value={value}
                defaultChecked={segment === value}
                className="h-4 w-4 accent-primary"
                required
              />
              {SEGMENT_LABELS[value]}
            </label>
          ))}
        </div>
        {fe.segment ? <p className="text-sm text-destructive">{fe.segment}</p> : null}
      </fieldset>

      <Field id="phone" label="Telefone do negócio" error={fe.phone}>
        <Input
          id="phone"
          name="phone"
          type="tel"
          inputMode="tel"
          autoComplete="tel"
          defaultValue={phone}
          placeholder="(21) 99999-1234"
          required
          aria-invalid={!!fe.phone}
        />
      </Field>

      <SubmitButton className="w-full">Continuar</SubmitButton>
    </form>
  );
}
