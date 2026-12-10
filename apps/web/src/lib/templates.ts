import "server-only";
import type { Segment } from "@avalia/shared";
import type { createClient } from "@/lib/supabase/server";

type Supabase = ReturnType<typeof createClient>;

/** Grava o template ativo do negócio (atualiza o existente ou cria a cópia própria). */
export async function saveActiveTemplate(
  supabase: Supabase,
  businessId: string,
  segment: Segment | null,
  body: string,
): Promise<{ error: string | null }> {
  const { data: active } = await supabase
    .from("templates")
    .select("id")
    .eq("business_id", businessId)
    .eq("is_active", true)
    .maybeSingle();

  const { error } = active
    ? await supabase.from("templates").update({ body, updated_at: new Date().toISOString() }).eq("id", active.id)
    : await supabase
        .from("templates")
        .insert({ business_id: businessId, segment, name: "Minha mensagem", body, is_active: true });
  if (error) console.error("[templates.save]", error.code, error.message);
  return { error: error ? error.message : null };
}

/** Template ativo do negócio, ou o preset global do segmento. */
export async function loadTemplateBody(supabase: Supabase, businessId: string, segment: Segment): Promise<string> {
  const { data: own } = await supabase
    .from("templates")
    .select("body")
    .eq("business_id", businessId)
    .eq("is_active", true)
    .maybeSingle();
  if (own?.body) return own.body;
  const { data: preset } = await supabase
    .from("templates")
    .select("body")
    .is("business_id", null)
    .eq("segment", segment)
    .limit(1)
    .maybeSingle();
  return preset?.body ?? "";
}
