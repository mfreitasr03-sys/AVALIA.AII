"use server";

import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { canSaveStep, progressAfterSaving, type OnboardingStep } from "@/lib/onboarding";
import {
  businessStepSchema,
  fieldErrorsFrom,
  formDataToObject,
  googleStepSchema,
  templateStepSchema,
  whatsappStepSchema,
  type FormState,
} from "@/lib/validation";

// Todas as gravações em businesses são UPDATE: o negócio já existe desde o signup
// (trigger handle_new_user) e o usuário não tem permissão de INSERT nessa tabela.

const GENERIC_ERROR = "Não foi possível salvar agora. Tente de novo em instantes.";
const PREVIOUS_STEP_ERROR = "Conclua o passo anterior antes de continuar.";

type Context = {
  supabase: ReturnType<typeof createClient>;
  businessId: string;
  completedStep: number;
};

async function loadContext(): Promise<Context> {
  const supabase = createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/login");

  const { data: business, error } = await supabase
    .from("businesses")
    .select("id, onboarding_step, onboarding_completed_at")
    .single();
  if (error || !business) throw new Error(`Negócio não encontrado: ${error?.message ?? "sem linha"}`);
  if (business.onboarding_completed_at) redirect("/dashboard");

  return { supabase, businessId: business.id, completedStep: business.onboarding_step };
}

async function markStep(ctx: Context, step: OnboardingStep): Promise<boolean> {
  const { error } = await ctx.supabase
    .from("businesses")
    .update({ onboarding_step: progressAfterSaving(step, ctx.completedStep) })
    .eq("id", ctx.businessId);
  if (error) console.error("[onboarding.markStep]", error.code, error.message);
  return !error;
}

// Passo 1 — dados do negócio
export async function saveBusinessStep(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = businessStepSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };

  const ctx = await loadContext();
  const { error } = await ctx.supabase
    .from("businesses")
    .update({
      name: parsed.data.name,
      segment: parsed.data.segment,
      phone_e164: parsed.data.phone,
      onboarding_step: progressAfterSaving(1, ctx.completedStep),
    })
    .eq("id", ctx.businessId);
  if (error) {
    console.error("[onboarding.step1]", error.code, error.message);
    return { error: GENERIC_ERROR };
  }
  redirect("/onboarding?passo=2");
}

// Passo 2 — link do Google
export async function saveGoogleStep(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = googleStepSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };

  const ctx = await loadContext();
  if (!canSaveStep(2, ctx.completedStep)) return { error: PREVIOUS_STEP_ERROR };

  const { error } = await ctx.supabase
    .from("businesses")
    .update({
      review_url: parsed.data.googleUrl.reviewUrl,
      google_place_id: parsed.data.googleUrl.placeId,
      onboarding_step: progressAfterSaving(2, ctx.completedStep),
    })
    .eq("id", ctx.businessId);
  if (error) {
    console.error("[onboarding.step2]", error.code, error.message);
    return { error: GENERIC_ERROR };
  }
  redirect("/onboarding?passo=3");
}

// Passo 3 — template da mensagem (cópia própria do negócio, marcada como ativa)
export async function saveTemplateStep(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = templateStepSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };

  const ctx = await loadContext();
  if (!canSaveStep(3, ctx.completedStep)) return { error: PREVIOUS_STEP_ERROR };

  const { data: business } = await ctx.supabase.from("businesses").select("segment").single();
  const { data: active } = await ctx.supabase
    .from("templates")
    .select("id")
    .eq("business_id", ctx.businessId)
    .eq("is_active", true)
    .maybeSingle();

  const now = new Date().toISOString();
  const { error } = active
    ? await ctx.supabase.from("templates").update({ body: parsed.data.body, updated_at: now }).eq("id", active.id)
    : await ctx.supabase.from("templates").insert({
        business_id: ctx.businessId,
        segment: business?.segment ?? null,
        name: "Minha mensagem",
        body: parsed.data.body,
        is_active: true,
      });
  if (error) {
    console.error("[onboarding.step3]", error.code, error.message);
    return { error: GENERIC_ERROR };
  }
  if (!(await markStep(ctx, 3))) return { error: GENERIC_ERROR };
  redirect("/onboarding?passo=4");
}

async function completeOnboarding(ctx: Context): Promise<FormState> {
  const { error } = await ctx.supabase
    .from("businesses")
    .update({ onboarding_step: 4, onboarding_completed_at: new Date().toISOString() })
    .eq("id", ctx.businessId);
  if (error) {
    console.error("[onboarding.complete]", error.code, error.message);
    return { error: GENERIC_ERROR };
  }
  redirect("/dashboard");
}

// Passo 4a — conectar WhatsApp (Z-API) e concluir
export async function connectWhatsappStep(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = whatsappStepSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };

  const ctx = await loadContext();
  if (!canSaveStep(4, ctx.completedStep)) return { error: PREVIOUS_STEP_ERROR };

  // O token vai para o Supabase Vault dentro da função; nunca é gravado em texto puro.
  const { error } = await ctx.supabase.rpc("connect_whatsapp", {
    p_instance_id: parsed.data.instanceId,
    p_token: parsed.data.token,
  });
  if (error) {
    console.error("[onboarding.step4]", error.code, error.message);
    if (error.code === "23505") {
      return { fieldErrors: { instanceId: "Esta instância já está ligada a outra conta." } };
    }
    return { error: "Não foi possível salvar a conexão do WhatsApp. Confira os dados ou configure depois." };
  }
  return completeOnboarding(ctx);
}

// Passo 4b — configurar o WhatsApp depois e concluir
export async function skipWhatsappStep(_prev: FormState, _formData: FormData): Promise<FormState> {
  const ctx = await loadContext();
  if (!canSaveStep(4, ctx.completedStep)) return { error: PREVIOUS_STEP_ERROR };
  return completeOnboarding(ctx);
}
