"use client";

import Link from "next/link";
import { useFormState } from "react-dom";
import { signUp } from "@/app/(auth)/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import type { FormState } from "@/lib/validation";

export function SignUpForm() {
  const [state, action] = useFormState<FormState, FormData>(signUp, {});
  const fe = state.fieldErrors ?? {};

  if (state.success) {
    return <Alert variant="success">{state.success}</Alert>;
  }

  return (
    <form action={action} className="space-y-4" noValidate>
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}

      <Field id="fullName" label="Seu nome" error={fe.fullName}>
        <Input id="fullName" name="fullName" autoComplete="name" required aria-invalid={!!fe.fullName} />
      </Field>
      <Field id="email" label="E-mail" error={fe.email}>
        <Input id="email" name="email" type="email" autoComplete="email" inputMode="email" required aria-invalid={!!fe.email} />
      </Field>
      <Field id="password" label="Senha" error={fe.password} hint="Mínimo de 8 caracteres.">
        <Input id="password" name="password" type="password" autoComplete="new-password" required aria-invalid={!!fe.password} />
      </Field>
      <Field id="whatsapp" label="Seu WhatsApp" error={fe.whatsapp} hint="Para avisos sobre a sua conta.">
        <Input
          id="whatsapp"
          name="whatsapp"
          type="tel"
          autoComplete="tel"
          inputMode="tel"
          placeholder="(21) 99999-1234"
          required
          aria-invalid={!!fe.whatsapp}
        />
      </Field>

      <div className="space-y-2">
        <label className="flex items-start gap-3 text-sm">
          <input type="checkbox" name="terms" className="mt-0.5 h-4 w-4 accent-primary" aria-invalid={!!fe.terms} />
          <span>
            Li e aceito os <span className="underline">Termos de Uso</span> e a{" "}
            <span className="underline">Política de Privacidade</span>.
          </span>
        </label>
        {fe.terms ? <p className="text-sm text-destructive">{fe.terms}</p> : null}
      </div>

      <SubmitButton className="w-full" pendingText="Criando conta...">
        Criar conta e começar o teste grátis
      </SubmitButton>
      <p className="text-center text-xs text-muted-foreground">7 dias grátis, sem cartão de crédito.</p>
      <p className="text-center text-sm text-muted-foreground">
        Já tem conta?{" "}
        <Link href="/login" className="font-medium text-primary underline-offset-4 hover:underline">
          Entrar
        </Link>
      </p>
    </form>
  );
}
