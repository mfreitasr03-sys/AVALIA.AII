"use client";

import { useState } from "react";
import { useFormState } from "react-dom";
import { OPT_OUT_FOOTER, TEMPLATE_MAX_LENGTH } from "@avalia/shared";
import { saveMessageSettings } from "@/app/(app)/configuracoes/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { renderTemplatePreview } from "@/lib/onboarding";
import type { FormState } from "@/lib/validation";

type Props = { body: string; businessName: string; delayHours: number; windowStart: string; windowEnd: string };

export function MessageSettingsForm(props: Props) {
  const [state, action] = useFormState<FormState, FormData>(saveMessageSettings, {});
  const [body, setBody] = useState(props.body);
  const fe = state.fieldErrors ?? {};

  return (
    <form action={action} className="space-y-5" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {state.success ? <Alert variant="success">{state.success}</Alert> : null}

      <Field id="body" label="Mensagem" error={fe.body} hint="Use {nome_cliente}, {nome_negocio} e {link_avaliacao}.">
        <Textarea id="body" name="body" value={body} onChange={(e) => setBody(e.target.value)} rows={7} aria-invalid={!!fe.body} />
      </Field>
      <p className="text-xs text-muted-foreground">
        {body.length}/{TEMPLATE_MAX_LENGTH} caracteres
      </p>
      <div className="whitespace-pre-wrap rounded-lg rounded-tl-none bg-[#dcf8c6] p-3 text-sm text-neutral-900">
        {renderTemplatePreview(body, props.businessName)}
        {"\n\n"}
        <span className="text-neutral-600">{OPT_OUT_FOOTER}</span>
      </div>

      <Field id="delayHours" label="Enviar quantas horas depois do atendimento?" error={fe.delayHours} hint="De 1 a 48 horas.">
        <Input id="delayHours" name="delayHours" type="number" min={1} max={48} step={1} defaultValue={props.delayHours} inputMode="numeric" />
      </Field>

      <div className="grid grid-cols-2 gap-4">
        <Field id="windowStart" label="Enviar a partir de" error={fe.windowStart}>
          <Input id="windowStart" name="windowStart" type="time" defaultValue={props.windowStart} />
        </Field>
        <Field id="windowEnd" label="Até" error={fe.windowEnd}>
          <Input id="windowEnd" name="windowEnd" type="time" defaultValue={props.windowEnd} />
        </Field>
      </div>
      <p className="text-xs text-muted-foreground">Envios de segunda a sábado. Fora do horário, a mensagem espera a próxima abertura.</p>

      <SubmitButton>Salvar</SubmitButton>
    </form>
  );
}
