"use server";

import { revalidatePath } from "next/cache";
import { requireReadyBusiness } from "@/lib/business";
import { createAdminClient } from "@/lib/supabase/admin";
import { createClient } from "@/lib/supabase/server";
import { saveActiveTemplate } from "@/lib/templates";
import {
  fieldErrorsFrom,
  formDataToObject,
  messageSettingsSchema,
  whatsappStepSchema,
  type FormState,
} from "@/lib/validation";

const GENERIC_ERROR = "Não foi possível salvar agora. Tente de novo em instantes.";

export async function saveMessageSettings(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = messageSettingsSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };
  const { business } = await requireReadyBusiness();
  const supabase = createClient();

  const { error } = await supabase
    .from("businesses")
    .update({
      delay_minutes: parsed.data.delayHours * 60,
      send_window_start: parsed.data.windowStart,
      send_window_end: parsed.data.windowEnd,
    })
    .eq("id", business.id);
  if (error) {
    console.error("[settings.message]", error.code, error.message);
    return { error: GENERIC_ERROR };
  }
  const template = await saveActiveTemplate(supabase, business.id, business.segment, parsed.data.body);
  if (template.error) return { error: GENERIC_ERROR };

  revalidatePath("/configuracoes");
  return { success: "Configurações salvas. Valem para os próximos atendimentos registrados." };
}

export async function saveWhatsappCredentials(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = whatsappStepSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };
  const { business } = await requireReadyBusiness();

  // Token vai para o Vault dentro da função; a conexão volta para pending_qr.
  const { error } = await createClient().rpc("connect_whatsapp", {
    p_instance_id: parsed.data.instanceId,
    p_token: parsed.data.token,
  });
  if (error) {
    console.error("[settings.whatsapp]", error.code, error.message);
    if (error.code === "23505") return { fieldErrors: { instanceId: "Esta instância já está ligada a outra conta." } };
    return { error: GENERIC_ERROR };
  }
  // Credencial nova: limpa erro anterior e força registrar os webhooks na próxima conexão.
  await createAdminClient()
    .from("whatsapp_connections")
    .update({ last_error: null, webhooks_registered_at: null })
    .eq("business_id", business.id);

  revalidatePath("/configuracoes");
  return { success: "Credenciais salvas. Agora toque em Conectar para ler o QR code." };
}
