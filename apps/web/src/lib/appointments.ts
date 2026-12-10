import "server-only";
import type { ConsentSource } from "@avalia/shared";
import { computeScheduledFor, type SendWindow } from "@/lib/sending/schedule";
import { generateMessageToken } from "@/lib/sending/render";
import type { AdminClient } from "@/lib/supabase/admin";
import type { BusinessRow, Database } from "@/types/database";

export type NewAppointment = {
  name: string;
  phone: string; // E.164
  servedAt: Date;
  /** Origem do consentimento dado agora; null = sem consentimento novo. */
  consentSource: ConsentSource | null;
  /** RN-07: importação com mais de 72h já entra descartada. */
  stale?: boolean;
};

export function businessWindow(business: BusinessRow): SendWindow {
  return {
    start: business.send_window_start,
    end: business.send_window_end,
    weekdays: business.send_weekdays,
    timezone: business.timezone,
  };
}

/**
 * Cria clientes (ou reaproveita pelo telefone), atendimentos e mensagens agendadas.
 * Usa o service role porque messages é só-leitura para o usuário; tudo é filtrado pelo business.id
 * vindo da sessão.
 */
export async function registerAppointments(
  admin: AdminClient,
  business: BusinessRow,
  entries: NewAppointment[],
  source: "manual" | "csv",
  csvImportId?: string,
): Promise<{ scheduled: number; skipped: number }> {
  if (entries.length === 0) return { scheduled: 0, skipped: 0 };
  const now = new Date().toISOString();
  const phones = entries.map((e) => e.phone);

  // 1. Clientes existentes
  const { data: existing, error: existingError } = await admin
    .from("customers")
    .select("id, phone_e164, consent_at")
    .eq("business_id", business.id)
    .in("phone_e164", phones);
  if (existingError) throw new Error(`customers.select: ${existingError.message}`);
  const byPhone = new Map((existing ?? []).map((c) => [c.phone_e164, c]));

  // 1b. E10 (RN-12): telefones que já pediram para sair não ganham pedido agendado.
  // Sem esta checagem, a reimportação contava o telefone como "agendado" e a mensagem só
  // era descartada depois, no worker (skipped_opt_out). O worker continua sendo a
  // barreira final: um SAIR que chegue depois da criação ainda barra o envio.
  const { data: optOuts, error: optOutError } = await admin
    .from("opt_outs")
    .select("phone_e164")
    .eq("business_id", business.id)
    .in("phone_e164", phones);
  if (optOutError) throw new Error(`opt_outs.select: ${optOutError.message}`);
  const optedOut = new Set((optOuts ?? []).map((o) => o.phone_e164));

  // 2. Novos clientes
  const toInsert = entries
    .filter((e) => !byPhone.has(e.phone))
    .map((e) => ({
      business_id: business.id,
      name: e.name,
      phone_e164: e.phone,
      consent_at: e.consentSource ? now : null,
      consent_source: e.consentSource,
    }));
  if (toInsert.length > 0) {
    const { data: inserted, error } = await admin
      .from("customers")
      .insert(toInsert)
      .select("id, phone_e164, consent_at");
    if (error) throw new Error(`customers.insert: ${error.message}`);
    for (const c of inserted ?? []) byPhone.set(c.phone_e164, c);
  }

  // 3. Clientes existentes: atualiza nome e registra consentimento novo, se veio
  for (const entry of entries) {
    const customer = byPhone.get(entry.phone);
    if (!customer || toInsert.some((c) => c.phone_e164 === entry.phone)) continue;
    const update: Database["public"]["Tables"]["customers"]["Update"] = { name: entry.name };
    if (entry.consentSource && !customer.consent_at) {
      update.consent_at = now;
      update.consent_source = entry.consentSource;
      customer.consent_at = now;
    }
    const { error } = await admin.from("customers").update(update).eq("id", customer.id).eq("business_id", business.id);
    if (error) throw new Error(`customers.update: ${error.message}`);
  }

  // 4. Atendimentos
  const { data: appointments, error: apptError } = await admin
    .from("appointments")
    .insert(
      entries.map((e) => ({
        business_id: business.id,
        customer_id: byPhone.get(e.phone)?.id ?? "",
        served_at: e.servedAt.toISOString(),
        source,
        csv_import_id: csvImportId ?? null,
      })),
    )
    .select("id, customer_id");
  if (apptError || !appointments) throw new Error(`appointments.insert: ${apptError?.message ?? "sem linhas"}`);

  // 5. Mensagens
  const { data: template } = await admin
    .from("templates")
    .select("id")
    .eq("business_id", business.id)
    .eq("is_active", true)
    .maybeSingle();
  const window = businessWindow(business);

  let scheduled = 0;
  let skipped = 0;
  const messages = appointments.map((appt, i) => {
    const entry = entries[i] as NewAppointment;
    const customer = byPhone.get(entry.phone);
    const base = {
      business_id: business.id,
      appointment_id: appt.id,
      customer_id: appt.customer_id,
      template_id: template?.id ?? null,
      token: generateMessageToken(),
      scheduled_for: computeScheduledFor(entry.servedAt, business.delay_minutes, window).toISOString(),
    };
    if (!customer?.consent_at) {
      skipped += 1;
      return { ...base, status: "skipped_no_consent" as const, failed_reason: "Cliente sem consentimento LGPD registrado." };
    }
    if (optedOut.has(entry.phone)) {
      skipped += 1;
      return { ...base, status: "skipped_opt_out" as const, failed_reason: "Cliente pediu para não receber mensagens." };
    }
    if (entry.stale) {
      skipped += 1;
      return { ...base, status: "skipped_stale" as const, failed_reason: "Atendimento com mais de 72h na importação." };
    }
    scheduled += 1;
    return { ...base, status: "scheduled" as const };
  });
  const { error: msgError } = await admin.from("messages").insert(messages);
  if (msgError) throw new Error(`messages.insert: ${msgError.message}`);

  return { scheduled, skipped };
}
