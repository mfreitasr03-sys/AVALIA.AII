"use client";

import Link from "next/link";
import { useFormState } from "react-dom";
import { signIn } from "@/app/(auth)/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Input } from "@/components/ui/input";
import type { FormState } from "@/lib/validation";

export function LoginForm({ next, notice }: { next?: string; notice?: string }) {
  const [state, action] = useFormState<FormState, FormData>(signIn, {});
  const fe = state.fieldErrors ?? {};

  return (
    <form action={action} className="space-y-4" noValidate>
      {notice ? <Alert>{notice}</Alert> : null}
      {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
      {next ? <input type="hidden" name="next" value={next} /> : null}

      <Field id="email" label="E-mail" error={fe.email}>
        <Input id="email" name="email" type="email" autoComplete="email" inputMode="email" required aria-invalid={!!fe.email} />
      </Field>
      <Field id="password" label="Senha" error={fe.password}>
        <Input id="password" name="password" type="password" autoComplete="current-password" required aria-invalid={!!fe.password} />
      </Field>

      <SubmitButton className="w-full" pendingText="Entrando...">
        Entrar
      </SubmitButton>
      <p className="text-center text-sm text-muted-foreground">
        Ainda não tem conta?{" "}
        <Link href="/cadastro" className="font-medium text-primary underline-offset-4 hover:underline">
          Teste grátis por 7 dias
        </Link>
      </p>
    </form>
  );
}
