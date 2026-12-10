"use client";

import { useState } from "react";
import { useFormState } from "react-dom";
import { OPT_OUT_FOOTER, TEMPLATE_MAX_LENGTH } from "@avalia/shared";
import { saveTemplateStep } from "@/app/(app)/onboarding/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Textarea } from "@/components/ui/textarea";
import { renderTemplatePreview } from "@/lib/onboarding";
import type { FormState } from "@/lib/validation";

export function TemplateStep({ initialBody, businessName }: { initialBody: string; businessName: string }) {
  const [state, action] = useFormState<FormState, FormData>(saveTemplateStep, {});
  const [body, setBody] = useState(initialBody);
  const fe = state.fieldErrors ?? {};
  const tooLong = body.length > TEMPLATE_MAX_LENGTH;

  return (
    <form action={action} className="space-y-5" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}

      <Field
        id="body"
        label="Mensagem que o cliente vai receber"
        error={fe.body}
        hint="Use {nome_cliente}, {nome_negocio} e {link_avaliacao}. O link é obrigatório."
      >
        <Textarea
          id="body"
          name="body"
          value={body}
          onChange={(event) => setBody(event.target.value)}
          rows={8}
          required
          aria-invalid={!!fe.body || tooLong}
        />
      </Field>
      <p className={tooLong ? "text-xs text-destructive" : "text-xs text-muted-foreground"}>
        {body.length}/{TEMPLATE_MAX_LENGTH} caracteres
      </p>

      <div className="space-y-2">
        <p className="text-sm font-medium">Prévia</p>
        <div className="whitespace-pre-wrap rounded-lg rounded-tl-none bg-[#dcf8c6] p-3 text-sm text-neutral-900 shadow-sm">
          {renderTemplatePreview(body, businessName)}
          {"\n\n"}
          <span className="text-neutral-600">{OPT_OUT_FOOTER}</span>
        </div>
        <p className="text-xs text-muted-foreground">
          A frase de descadastro é adicionada automaticamente a toda mensagem.
        </p>
      </div>

      <SubmitButton className="w-full">Continuar</SubmitButton>
    </form>
  );
}
