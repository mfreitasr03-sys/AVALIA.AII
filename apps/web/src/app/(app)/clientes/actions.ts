"use server";

import { revalidatePath } from "next/cache";
import { z } from "zod";
import { requireReadyBusiness } from "@/lib/business";
import { CANCELABLE_STATUSES } from "@/lib/message-status";
import { parseAppointmentsCsv, type CsvPreview } from "@/lib/csv";
import { registerAppointments } from "@/lib/appointments";
import { parseLocalDateTime } from "@/lib/sending/schedule";
import { createAdminClient } from "@/lib/supabase/admin";
import { createClient } from "@/lib/supabase/server";
import { processClaimedMessage } from "@/lib/sending/worker";
import { appointmentSchema, fieldErrorsFrom, formDataToObject, type FormState } from "@/lib/validation";

const GENERIC_ERROR = "Não foi possível salvar agora. Tente de novo em instantes.";
const HOUR = 3_600_000;

function timeLabel(date: Date, timezone: string): string {
  return new Intl.DateTimeFormat("pt-BR", { timeZone: timezone, dateStyle: "short", timeStyle: "short" }).format(date);
}

export async function addAppointment(_prev: FormState, formData: FormData): Promise<FormState> {
  const parsed = appointmentSchema.safeParse(formDataToObject(formData));
  if (!parsed.success) return { fieldErrors: fieldErrorsFrom(parsed.error) };
  const { business } = await requireReadyBusiness();

  const servedAt = parseLocalDateTime(parsed.data.servedAt, business.timezone);
  const now = Date.now();
  if (!servedAt) return { fieldErrors: { servedAt: "Data ou hora inválida." } };
  if (servedAt.getTime() > now + HOUR) return { fieldErrors: { servedAt: "O atendimento não pode estar no futuro." } };
  if (servedAt.getTime() < now - 7 * 24 * HOUR) {
    return { fieldErrors: { servedAt: "Registre atendimentos de até 7 dias atrás." } };
  }

  try {
    const result = await registerAppointments(
      createAdminClient(),
      business,
      [
        {
          name: parsed.data.name,
          phone: parsed.data.phone,
          servedAt,
          consentSource: parsed.data.consent === "on" ? "manual" : null,
        },
      ],
      "manual",
    );
    revalidatePath("/clientes");
    revalidatePath("/dashboard");
    if (result.scheduled === 0) {
      return { success: "Atendimento salvo, mas sem consentimento registrado: o pedido de avaliação não será enviado." };
    }
    const scheduledFor = new Date(servedAt.getTime() + business.delay_minutes * 60_000);
    return { success: `Atendimento salvo. Pedido de avaliação agendado (a partir de ${timeLabel(scheduledFor, business.timezone)}).` };
  } catch (error) {
    console.error("[clientes.add]", error instanceof Error ? error.message : error);
    return { error: GENERIC_ERROR };
  }
}

export type CsvPreviewResult = CsvPreview & { stale: number };

export async function previewCsv(text: string): Promise<CsvPreviewResult> {
  const { business } = await requireReadyBusiness();
  const preview = parseAppointmentsCsv(text, {
    timezone: business.timezone,
    defaultTime: business.default_service_time,
    now: new Date(),
  });
  return { ...preview, stale: preview.rows.filter((r) => r.stale).length };
}

export async function importCsv(_prev: FormState, formData: FormData): Promise<FormState> {
  const text = formData.get("csv");
  const filename = String(formData.get("filename") ?? "importacao.csv").slice(0, 200);
  if (typeof text !== "string" || text.trim() === "") return { error: "Escolha um arquivo CSV." };
  if (formData.get("declaration") !== "on") {
    return { fieldErrors: { declaration: "Confirme que os clientes autorizaram receber mensagens." } };
  }

  const { business } = await requireReadyBusiness();
  const now = new Date();
  const preview = parseAppointmentsCsv(text, {
    timezone: business.timezone,
    defaultTime: business.default_service_time,
    now,
  });
  if (preview.fatal) return { error: preview.fatal };
  if (preview.rows.length === 0) return { error: "Nenhuma linha válida para importar." };

  const admin = createAdminClient();
  try {
    const { data: record, error } = await admin
      .from("csv_imports")
      .insert({
        business_id: business.id,
        filename,
        total_rows: preview.rows.length + preview.errors.length + preview.duplicates,
        valid_rows: preview.rows.length,
        error_rows: preview.errors.length,
        duplicate_rows: preview.duplicates,
        errors: preview.errors,
        consent_declared_at: now.toISOString(),
        confirmed_at: now.toISOString(),
      })
      .select("id")
      .single();
    if (error || !record) throw new Error(`csv_imports.insert: ${error?.message ?? "sem linha"}`);

    const result = await registerAppointments(
      admin,
      business,
      preview.rows.map((row) => ({
        name: row.name,
        phone: row.phone,
        servedAt: new Date(row.servedAt),
        consentSource: "csv_declaration",
        stale: row.stale,
      })),
      "csv",
      record.id,
    );
    revalidatePath("/clientes");
    revalidatePath("/dashboard");
    return {
      success: `${preview.rows.length} atendimentos importados: ${result.scheduled} pedidos agendados, ${result.skipped} não serão enviados.`,
    };
  } catch (error) {
    console.error("[clientes.importCsv]", error instanceof Error ? error.message : error);
    return { error: GENERIC_ERROR };
  }
}

export async function cancelMessage(messageId: string): Promise<{ error?: string }> {
  const { business } = await requireReadyBusiness();
  const { data, error } = await createAdminClient()
    .from("messages")
    .update({ status: "canceled", failed_reason: "Cancelado pelo estabelecimento." })
    .eq("id", messageId)
    .eq("business_id", business.id)
    .in("status", [...CANCELABLE_STATUSES])
    .select("id");
  if (error) return { error: GENERIC_ERROR };
  if (!data?.length) return { error: "Este envio não pode mais ser cancelado." };
  revalidatePath("/clientes");
  return {};
}

/** LGPD: exclui os dados do titular (cliente, atendimentos, mensagens e cliques). O opt-out, se houver, permanece. */
export async function deleteCustomer(customerId: string): Promise<{ error?: string }> {
  await requireReadyBusiness();
  const { data, error } = await createClient().from("customers").delete().eq("id", customerId).select("id");
  if (error) return { error: GENERIC_ERROR };
  if (!data?.length) return { error: "Cliente não encontrado." };
  revalidatePath("/clientes");
  revalidatePath("/dashboard");
  return {};
}

const sendNowSchema = z.object({ messageId: z.string().uuid(), confirmUncertain: z.boolean() });

/** "Disparar agora": ignora o tempo de espera, mas respeita consentimento, opt-out, limite, conexão e horário. */
export async function sendNow(messageId: string, confirmUncertain = false): Promise<{ error?: string; success?: string }> {
  const parsed = sendNowSchema.safeParse({ messageId, confirmUncertain });
  if (!parsed.success) return { error: GENERIC_ERROR };
  const { business } = await requireReadyBusiness();
  const admin = createAdminClient();
  const { data: claimed, error } = await admin.rpc("claim_message", {
    p_message_id: parsed.data.messageId,
    p_business_id: business.id,
    // Envio incerto só é reservado com confirmação explícita (a proteção está no banco).
    p_confirm_uncertain: parsed.data.confirmUncertain,
  });
  if (error) {
    console.error("[clientes.sendNow]", error.message);
    return { error: GENERIC_ERROR };
  }
  const message = claimed?.[0];
  if (!message) return { error: "Este pedido não pode ser disparado agora (já enviado, cancelado ou em envio)." };

  const outcome = await processClaimedMessage(admin, message, { manual: true });
  revalidatePath("/clientes");
  revalidatePath("/dashboard");
  if (outcome.result === "sent") return { success: "Pedido de avaliação enviado." };
  if (outcome.result === "uncertain") return { error: outcome.detail };
  if (outcome.result === "rescheduled") return { success: `${outcome.detail} Enviaremos na próxima abertura do horário.` };
  return { error: outcome.detail };
}
