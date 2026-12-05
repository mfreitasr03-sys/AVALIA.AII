"use client";

import { useFormState } from "react-dom";
import { connectWhatsappStep, skipWhatsappStep } from "@/app/(app)/onboarding/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import type { FormState } from "@/lib/validation";

export function WhatsappStep({ instanceId }: { instanceId: string }) {
  const [connectState, connectAction] = useFormState<FormState, FormData>(connectWhatsappStep, {});
  const [skipState, skipAction] = useFormState<FormState, FormData>(skipWhatsappStep, {});
  const fe = connectState.fieldErrors ?? {};
  const error = connectState.error ?? skipState.error;

  return (
    <div className="space-y-6">
      {error ? <Alert variant="destructive">{error}</Alert> : null}

      <form action={connectAction} className="space-y-5" noValidate>
        <p className="text-sm text-muted-foreground">
          No painel da Z-API, abra a sua instância e copie o <strong>ID da instância</strong> e o{" "}
          <strong>Token</strong>. O token fica guardado de forma criptografada.
        </p>
        <Field id="instanceId" label="ID da instância (Z-API)" error={fe.instanceId}>
          <Input
            id="instanceId"
            name="instanceId"
            defaultValue={instanceId}
            autoComplete="off"
            spellCheck={false}
            required
            aria-invalid={!!fe.instanceId}
          />
        </Field>
        <Field id="token" label="Token da instância (Z-API)" error={fe.token}>
          <Input
            id="token"
            name="token"
            type="password"
            autoComplete="off"
            spellCheck={false}
            required
            aria-invalid={!!fe.token}
          />
        </Field>
        <SubmitButton className="w-full" pendingText="Conectando...">
          Conectar e concluir
        </SubmitButton>
      </form>

      <form action={skipAction} className="border-t pt-5">
        <SubmitButton variant="outline" className="w-full" pendingText="Concluindo...">
          Configurar depois
        </SubmitButton>
        <p className="mt-2 text-center text-xs text-muted-foreground">
          Sem o WhatsApp conectado, nenhuma mensagem é enviada.
        </p>
      </form>
    </div>
  );
}
