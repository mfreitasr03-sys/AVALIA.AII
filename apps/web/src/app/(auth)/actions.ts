"use server";

import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { getAppUrl } from "@/lib/env";
import { TERMS_VERSION } from "@/lib/constants";
import { homePathFor } from "@/lib/onboarding";
import { safeNextPath } from "@/lib/routes";
import {
  fieldErrorsFrom,
  formDataToObject,
  signInSchema,
  signUpSchema,
  type FormState,
} from "@/lib/validation";

export async function signUp(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = signUpSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };
  const { fullName, email, password, whatsapp } = parsed.data;

  const supabase = createClient();
  const { data, error } = await supabase.auth.signUp({
    email,
    password,
    options: {
      emailRedirectTo: `${getAppUrl()}/api/auth/callback?next=/onboarding`,
      // Lido pelo trigger handle_new_user, que cria o negócio e o trial de 7 dias.
      data: {
        full_name: fullName,
        owner_whatsapp: whatsapp,
        terms_version: TERMS_VERSION,
        terms_accepted_at: new Date().toISOString(),
      },
    },
  });

  if (error) {
    if (error.code === "user_already_exists") {
      return { fieldErrors: { email: "Já existe uma conta com este e-mail. Entre pela tela de login." } };
    }
    if (error.code === "weak_password") {
      return { fieldErrors: { password: "Senha fraca. Use letras e números, com pelo menos 8 caracteres." } };
    }
    console.error("[signUp]", error.code, error.message);
    return { error: "Não foi possível criar sua conta agora. Tente de novo em instantes." };
  }

  // Confirmação de e-mail desligada no Supabase: a sessão já vem pronta.
  if (data.session) redirect("/onboarding");

  return {
    success: `Quase lá! Enviamos um link de confirmação para ${email}. Abra o e-mail para ativar sua conta.`,
  };
}

export async function signIn(_prev: FormState, formData: FormData): Promise<FormState> {
  const raw = formDataToObject(formData);
  const parsed = signInSchema.safeParse(raw);
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };

  const supabase = createClient();
  const { error } = await supabase.auth.signInWithPassword(parsed.data);
  if (error) {
    if (error.code === "email_not_confirmed") {
      return { error: "Confirme seu e-mail antes de entrar. Procure o link na sua caixa de entrada." };
    }
    return { error: "E-mail ou senha incorretos." };
  }

  const { data: business } = await supabase.from("businesses").select("onboarding_completed_at").single();
  const next = raw.next ? safeNextPath(raw.next) : undefined;
  redirect(business ? homePathFor(business, next) : "/onboarding");
}

export async function signOut(): Promise<void> {
  const supabase = createClient();
  await supabase.auth.signOut();
  redirect("/login");
}
