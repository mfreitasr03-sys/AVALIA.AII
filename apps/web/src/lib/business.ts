import "server-only";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import type { BusinessRow } from "@/types/database";

import { isOnboardingComplete } from "@/lib/onboarding";

export { homePathFor, isOnboardingComplete } from "@/lib/onboarding";

/**
 * Usuário logado + negócio dele. Redireciona para /login sem sessão.
 * O negócio é criado pelo trigger de signup (handle_new_user), nunca pelo app.
 */
export async function requireBusiness(): Promise<{ business: BusinessRow; userId: string }> {
  const supabase = createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/login");

  const { data: business, error } = await supabase.from("businesses").select("*").single();
  if (error || !business) {
    throw new Error(`Negócio não encontrado para o usuário ${user.id}: ${error?.message ?? "sem linha"}`);
  }
  return { business, userId: user.id };
}

/** Telas do produto: exigem onboarding concluído. */
export async function requireReadyBusiness(): Promise<{ business: BusinessRow; userId: string }> {
  const result = await requireBusiness();
  if (!isOnboardingComplete(result.business)) redirect("/onboarding");
  return result;
}
