"use client";

import { useEffect, useRef } from "react";
import { useFormState } from "react-dom";
import { addAppointment } from "@/app/(app)/clientes/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import type { FormState } from "@/lib/validation";

export function AddAppointmentForm({ nowLocal }: { nowLocal: string }) {
  const [state, action] = useFormState<FormState, FormData>(addAppointment, {});
  const formRef = useRef<HTMLFormElement>(null);
  const fe = state.fieldErrors ?? {};

  useEffect(() => {
    if (state.success) formRef.current?.reset();
  }, [state]);

  return (
    <form ref={formRef} action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}

      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="name" label="Nome do cliente" error={fe.name}>
          <Input id="name" name="name" autoComplete="off" aria-invalid={!!fe.name} />
        </Field>
        <Field id="phone" label="WhatsApp" error={fe.phone}>
          <Input id="phone" name="phone" type="tel" inputMode="tel" placeholder="(21) 99999-1234" aria-invalid={!!fe.phone} />
        </Field>
      </div>
      <Field id="servedAt" label="Data e hora do atendimento" error={fe.servedAt}>
        <Input id="servedAt" name="servedAt" type="datetime-local" defaultValue={nowLocal} max={nowLocal} aria-invalid={!!fe.servedAt} />
      </Field>
      <label className="flex items-start gap-3 text-sm">
        <input type="checkbox" name="consent" className="mt-0.5 h-4 w-4 accent-primary" />
        <span>O cliente autorizou receber mensagens deste estabelecimento pelo WhatsApp.</span>
      </label>
      <SubmitButton>Salvar atendimento</SubmitButton>
    </form>
  );
}
