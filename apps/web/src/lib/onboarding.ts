// Regras puras do onboarding (sem I/O), testadas em Vitest.

export const ONBOARDING_STEPS = [
  { step: 1, title: "Seu negócio" },
  { step: 2, title: "Seu Google" },
  { step: 3, title: "Sua mensagem" },
  { step: 4, title: "Seu WhatsApp" },
] as const;

/** Tipos oferecidos no onboarding (subconjunto de segment_t com template pronto). */
export const ONBOARDING_SEGMENTS = ["salao", "barbearia", "estetica"] as const;
export const SEGMENT_LABELS: Record<(typeof ONBOARDING_SEGMENTS)[number], string> = {
  salao: "Salão de beleza",
  barbearia: "Barbearia",
  estetica: "Clínica (estética ou odontologia)",
};

export type OnboardingStep = 1 | 2 | 3 | 4;
export const LAST_STEP: OnboardingStep = 4;

type OnboardingFields = { onboarding_step: number; onboarding_completed_at: string | null };

export function isOnboardingComplete(business: Pick<OnboardingFields, "onboarding_completed_at">): boolean {
  return business.onboarding_completed_at !== null;
}

/** Destino depois do login: onboarding pendente sempre leva ao /onboarding. */
export function homePathFor(business: Pick<OnboardingFields, "onboarding_completed_at">, next?: string): string {
  if (!isOnboardingComplete(business)) return "/onboarding";
  return next ?? "/dashboard";
}

/** Passo mais adiantado que o dono pode abrir: o seguinte ao último concluído. */
export function maxReachableStep(completedStep: number): OnboardingStep {
  return Math.min(Math.max(completedStep + 1, 1), LAST_STEP) as OnboardingStep;
}

/** Passo a exibir a partir de ?passo=N: nunca além do alcançável (não deixa pular obrigatórios). */
export function resolveStep(requested: string | undefined, completedStep: number): OnboardingStep {
  const max = maxReachableStep(completedStep);
  const n = Number(requested);
  if (!Number.isInteger(n) || n < 1) return max;
  return Math.min(n, max) as OnboardingStep;
}

/** Um passo só pode ser salvo se todos os anteriores estiverem concluídos. */
export function canSaveStep(step: OnboardingStep, completedStep: number): boolean {
  return completedStep >= step - 1;
}

/** Salvar um passo anterior não faz o progresso voltar. */
export function progressAfterSaving(step: OnboardingStep, completedStep: number): number {
  return Math.max(step, completedStep);
}

/** Preenche o template com dados de exemplo para a prévia. */
export function renderTemplatePreview(body: string, businessName: string): string {
  return body
    .replaceAll("{nome_cliente}", "Ana")
    .replaceAll("{nome_negocio}", businessName)
    .replaceAll("{link_avaliacao}", "https://anota.ai/r/k7Qm2xPa");
}
