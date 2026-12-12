import "server-only";
import { SEND_RULES } from "@avalia/shared";
import { getServerConfig } from "@/lib/env";
import { businessWindow } from "@/lib/appointments";
import type { AdminClient } from "@/lib/supabase/admin";
import { applyConnectionEvent, getConnection, zapiClientFor } from "@/lib/whatsapp/service";
import { ZapiError } from "@/lib/whatsapp/zapi";
import type { Database, MessageRow } from "@/types/database";
import { afterSendFailure, decideMessage, QUOTA_REASON, type Decision } from "./decide";
import { isOptedOut } from "./opt-out";
import { buildShortLink, renderMessage, toZapiPhone } from "./render";
import { startOfLocalDay } from "./schedule";

type MessageUpdate = Database["public"]["Tables"]["messages"]["Update"];

/** Mensagem segurada (sem WhatsApp ou sem assinatura) volta a ser avaliada daqui a 15 min. */
const HOLD_RECHECK_MS = 15 * 60_000;
const DAY_MS = 86_400_000;

export type ProcessOutcome = { messageId: string; result: "sent" | "skipped" | "held" | "rescheduled" | "retry" | "failed" | "uncertain"; detail: string };

/**
 * Processa uma mensagem já reservada (status 'sending').
 * Toda saída grava um status final ou devolve a mensagem para a fila; nunca fica em 'sending'.
 */
export async function processClaimedMessage(
  admin: AdminClient,
  message: MessageRow,
  options: { manual?: boolean; now?: Date } = {},
): Promise<ProcessOutcome> {
  const now = options.now ?? new Date();
  try {
    return await process(admin, message, now, options.manual === true);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    console.error("[worker.process]", message.id, detail);
    // Erro nosso (banco, código): devolve para a fila em 5 min, sem gastar tentativa.
    await update(admin, message.id, {
      status: "scheduled",
      scheduled_for: new Date(now.getTime() + 5 * 60_000).toISOString(),
      failed_reason: "Erro interno ao processar; nova tentativa em 5 minutos.",
    });
    return { messageId: message.id, result: "retry", detail };
  }
}

async function process(admin: AdminClient, message: MessageRow, now: Date, manual: boolean): Promise<ProcessOutcome> {
  const businessId = message.business_id;
  // E12v.2: mensagem de teste (RN-04) pode não ter cliente/atendimento; o
  // caminho de teste é da fatia do worker (E12v.5). Até lá, não despacha.
  if (!message.appointment_id || !message.customer_id) {
    const reason = "Envio de teste ainda não disponível nesta versão.";
    await update(admin, message.id, { status: "waiting_connection", failed_reason: reason });
    return { messageId: message.id, result: "skipped", detail: reason };
  }
  const appointmentId = message.appointment_id;
  const customerId = message.customer_id;

  const [business, appointment, customer, subscription, connection, template] = await Promise.all([
    one(admin.from("businesses").select("*").eq("id", businessId).single()),
    one(admin.from("appointments").select("served_at").eq("id", appointmentId).single()),
    one(admin.from("customers").select("name, phone_e164, consent_at").eq("id", customerId).single()),
    admin.from("subscriptions").select("status, trial_ends_at").eq("business_id", businessId).maybeSingle().then((r) => r.data),
    getConnection(admin, businessId),
    loadTemplate(admin, businessId, message.template_id),
  ]);

  // E2.1 (follow-up M1 da E2): segunda barreira contra envio de conta excluída. O claim no
  // banco já não reserva mensagem de negócio com deleted_at, mas uma mensagem reservada um
  // instante antes da exclusão chegaria até aqui — não envia e encerra como 'canceled'
  // (status terminal já existente), em vez de devolvê-la à fila.
  if (business.deleted_at) {
    const reason = "Conta excluída pelo dono; envio cancelado.";
    await update(admin, message.id, { status: "canceled", failed_reason: reason });
    return { messageId: message.id, result: "skipped", detail: reason };
  }

  const window = businessWindow(business);
  const duplicateSince = new Date(now.getTime() - SEND_RULES.duplicateWindowDays * DAY_MS).toISOString();
  const [optedOut, recent, recentUncertain, sentThisMonth, sentToday, availableCredits, packCredits] = await Promise.all([
    // E12v §4.6: casamento do SAIR na forma canônica (cliente legado sem o 9
    // casa com opt-out gravado com o 9, e vice-versa), em consulta dirigida
    // às formas do telefone — buscar todos os opt-outs do negócio truncaria
    // no teto de linhas do PostgREST e deixaria SAIR passar (ALTO-1).
    isOptedOut(admin, businessId, customer.phone_e164),
    admin
      .from("messages")
      .select("id")
      .eq("customer_id", customerId)
      .eq("status", "sent")
      .neq("id", message.id)
      .gte("sent_at", duplicateSince)
      .limit(1)
      .then((r) => r.data ?? []),
    // RN-09: envio incerto conta como possivelmente enviado (não gera outro pedido automático)
    admin
      .from("messages")
      .select("id")
      .eq("customer_id", customerId)
      .eq("status", "send_uncertain")
      .neq("id", message.id)
      .gte("claimed_at", duplicateSince)
      .limit(1)
      .then((r) => r.data ?? []),
    admin.rpc("sent_this_month", { p_business_id: businessId }).then((r) => {
      if (r.error) throw new Error(`sent_this_month: ${r.error.message}`);
      return r.data ?? 0;
    }),
    admin
      .from("messages")
      .select("id", { count: "exact", head: true })
      .eq("business_id", businessId)
      .eq("status", "sent")
      .eq("is_test", false)
      .gte("sent_at", startOfLocalDay(now, business.timezone).toISOString())
      .then((r) => r.count ?? 0),
    message.is_test
      ? Promise.resolve(Number.MAX_SAFE_INTEGER) // teste do dono não consome crédito
      : admin.rpc("available_credits", { p_business_id: businessId }).then((r) => {
          if (r.error) throw new Error(`available_credits: ${r.error.code ?? r.error.message}`);
          return r.data ?? 0;
        }),
    // C4d: saldo só de pacotes (validade própria, qualquer status). Teste do dono não usa pacote:
    // 0 mantém o comportamento anterior (teste em expired/canceled continua paused_billing).
    message.is_test
      ? Promise.resolve(0)
      : admin.rpc("available_pack_credits", { p_business_id: businessId }).then((r) => {
          if (r.error) throw new Error(`available_pack_credits: ${r.error.code ?? r.error.message}`);
          return r.data ?? 0;
        }),
  ]);

  const decision: Decision = decideMessage({
    now,
    dueAt: new Date(new Date(appointment.served_at).getTime() + business.delay_minutes * 60_000),
    hasConsent: customer.consent_at !== null,
    optedOut,
    sentRecentlyToSamePhone: recent.length > 0 || recentUncertain.length > 0,
    subscriptionStatus: subscription?.status ?? null,
    trialEndsAt: subscription?.trial_ends_at ? new Date(subscription.trial_ends_at) : null,
    availableCredits,
    packCredits,
    sentThisMonth,
    monthlyLimit: business.monthly_send_limit,
    sentToday,
    connectionStatus: connection?.status ?? null,
    hasReviewUrl: Boolean(business.review_url),
    hasTemplate: template !== null,
    window,
    manual,
  });

  switch (decision.kind) {
    case "skip":
      await update(admin, message.id, { status: decision.status, failed_reason: decision.reason });
      return { messageId: message.id, result: "skipped", detail: decision.reason };
    case "hold":
      await update(admin, message.id, {
        status: decision.status,
        failed_reason: decision.reason,
        scheduled_for: new Date(now.getTime() + HOLD_RECHECK_MS).toISOString(),
      });
      return { messageId: message.id, result: "held", detail: decision.reason };
    case "reschedule":
      await update(admin, message.id, {
        status: "scheduled",
        scheduled_for: decision.at.toISOString(),
        failed_reason: decision.reason,
      });
      return { messageId: message.id, result: "rescheduled", detail: decision.reason };
    case "fail":
      await update(admin, message.id, { status: "failed", failed_reason: decision.reason });
      return { messageId: message.id, result: "failed", detail: decision.reason };
    case "send":
      break;
  }

  const client = await zapiClientFor(admin, businessId);
  if (!client || !template || !connection) {
    await update(admin, message.id, {
      status: "waiting_connection",
      failed_reason: "WhatsApp do negócio não está conectado.",
      scheduled_for: new Date(now.getTime() + HOLD_RECHECK_MS).toISOString(),
    });
    return { messageId: message.id, result: "held", detail: "sem credenciais" };
  }

  // RN-19: reserva atômica de 1 crédito imediatamente antes do envio (idempotente por mensagem).
  const reservation = await reserveCredit(admin, message.id);
  if (reservation === "ineligible" || reservation === "no_credit") {
    const paused = reservation === "ineligible";
    const reason = paused ? "Teste grátis encerrado ou assinatura inativa." : QUOTA_REASON;
    await update(admin, message.id, {
      status: paused ? "paused_billing" : "paused_quota",
      failed_reason: reason,
      scheduled_for: new Date(now.getTime() + HOLD_RECHECK_MS).toISOString(),
    });
    return { messageId: message.id, result: "held", detail: reason };
  }

  const text = renderMessage(template.body, {
    customerName: customer.name,
    businessName: business.name,
    link: buildShortLink(getServerConfig().shortLinkBase, message.token),
  });

  let sent: { messageId: string; zaapId: string | null };
  try {
    sent = await client.sendText(toZapiPhone(customer.phone_e164), text);
  } catch (error) {
    const zapiError =
      error instanceof ZapiError
        ? error
        : new ZapiError(error instanceof Error ? error.message : String(error), "transient", null, true);
    const outcome = afterSendFailure(now, message.attempts, {
      kind: zapiError.kind,
      message: zapiError.message,
      uncertain: zapiError.uncertain,
    });

    // Crédito só volta quando a Z-API recusou de forma confirmada. Resultado incerto mantém o consumo:
    // a mensagem pode ter saído; o reenvio confirmado pelo dono reaproveita a mesma reserva, sem nova cobrança.
    if (!zapiError.uncertain && reservation !== "test") await releaseCredit(admin, message.id);

    if (zapiError.kind === "auth") {
      await applyConnectionEvent(admin, connection, {
        type: "auth_failed",
        error: "A Z-API recusou o ID ou o token. Confira as credenciais em Configurações.",
      });
    } else if (zapiError.kind === "not_connected") {
      await applyConnectionEvent(admin, connection, { type: "disconnected", error: "WhatsApp desconectado durante o envio." });
    }

    if (outcome.kind === "retry") {
      await update(admin, message.id, {
        status: "scheduled",
        scheduled_for: outcome.at.toISOString(),
        attempts: outcome.attempts,
        failed_reason: outcome.reason,
      });
      return { messageId: message.id, result: "retry", detail: outcome.reason };
    }
    if (outcome.kind === "uncertain") {
      await update(admin, message.id, { status: "send_uncertain", attempts: outcome.attempts, failed_reason: outcome.reason });
      return { messageId: message.id, result: "uncertain", detail: outcome.reason };
    }
    if (outcome.kind === "hold") {
      await update(admin, message.id, {
        status: "waiting_connection",
        attempts: outcome.attempts,
        failed_reason: outcome.reason,
        scheduled_for: new Date(now.getTime() + HOLD_RECHECK_MS).toISOString(),
      });
      return { messageId: message.id, result: "held", detail: outcome.reason };
    }
    await update(admin, message.id, { status: "failed", attempts: outcome.attempts, failed_reason: outcome.reason });
    return { messageId: message.id, result: "failed", detail: outcome.reason };
  }

  // A partir daqui a mensagem JÁ FOI ENTREGUE à Z-API: nunca reagendar nem reenviar.
  const persisted = await persistSent(admin, message.id, {
    status: "sent",
    sent_at: new Date().toISOString(),
    provider_message_id: sent.messageId,
    attempts: message.attempts + 1,
    template_id: template.id,
    failed_reason: null,
  });
  if (!persisted) {
    return {
      messageId: message.id,
      result: "sent",
      detail: `${sent.messageId} enviada, mas o resultado não foi gravado; fica em 'sending' e vira 'failed' em 10 min, sem reenvio`,
    };
  }
  return { messageId: message.id, result: "sent", detail: sent.messageId };
}

async function reserveCredit(admin: AdminClient, messageId: string) {
  const { data, error } = await admin.rpc("reserve_credit", { p_message_id: messageId });
  if (error) throw new Error(`reserve_credit: ${error.code ?? error.message}`);
  return data;
}

/** Devolve o crédito de um envio recusado. Nunca lança: se falhar, o consumo fica e a reserva é reaproveitada. */
async function releaseCredit(admin: AdminClient, messageId: string): Promise<void> {
  try {
    const { error } = await admin.rpc("release_credit", { p_message_id: messageId });
    if (error) console.error("[worker.releaseCredit]", messageId, error.code ?? error.message);
  } catch (error) {
    console.error("[worker.releaseCredit]", messageId, error instanceof Error ? error.message : error);
  }
}

/** Intervalos entre tentativas de gravar o resultado de um envio já feito. */
export const PERSIST_SENT_RETRY_MS = [0, 300, 1_000] as const;

/**
 * Grava o resultado de um envio bem-sucedido. Nunca lança: se todas as tentativas falharem, a mensagem
 * continua em 'sending' e a limpeza de claim_due_messages a marca como 'failed' após 10 min, sem reenviar.
 */
async function persistSent(admin: AdminClient, id: string, values: MessageUpdate): Promise<boolean> {
  for (const delay of PERSIST_SENT_RETRY_MS) {
    if (delay > 0) await new Promise((resolve) => setTimeout(resolve, delay));
    try {
      await update(admin, id, values);
      return true;
    } catch (error) {
      console.error("[worker.persistSent]", id, error instanceof Error ? error.message : error);
    }
  }
  return false;
}

async function loadTemplate(
  admin: AdminClient,
  businessId: string,
  templateId: string | null,
): Promise<{ id: string; body: string } | null> {
  if (templateId) {
    const { data } = await admin.from("templates").select("id, body").eq("id", templateId).maybeSingle();
    if (data) return data;
  }
  const { data } = await admin
    .from("templates")
    .select("id, body")
    .eq("business_id", businessId)
    .eq("is_active", true)
    .maybeSingle();
  return data;
}

async function update(admin: AdminClient, id: string, values: MessageUpdate): Promise<void> {
  const { error } = await admin.from("messages").update(values).eq("id", id);
  if (error) throw new Error(`messages.update: ${error.message}`);
}

async function one<T>(query: PromiseLike<{ data: T; error: { message: string } | null }>): Promise<NonNullable<T>> {
  const { data, error } = await query;
  if (error || data === null || data === undefined) throw new Error(error?.message ?? "registro não encontrado");
  return data;
}

/** Uma execução do cron: reserva até `limit` mensagens (no máximo 1 por negócio) e processa. */
export async function runSendQueue(admin: AdminClient, limit = 50, concurrency = 5) {
  const { data: claimed, error } = await admin.rpc("claim_due_messages", { p_limit: limit });
  if (error) throw new Error(`claim_due_messages: ${error.message}`);
  const queue = [...(claimed ?? [])];
  const outcomes: ProcessOutcome[] = [];

  // Negócios diferentes, números diferentes: dá para processar em paralelo sem ferir o ritmo por número.
  async function workerLoop() {
    for (let message = queue.shift(); message; message = queue.shift()) {
      outcomes.push(await processClaimedMessage(admin, message));
    }
  }
  await Promise.all(Array.from({ length: Math.min(concurrency, queue.length) }, workerLoop));

  const summary = outcomes.reduce<Record<ProcessOutcome["result"], number>>(
    (acc, o) => ({ ...acc, [o.result]: acc[o.result] + 1 }),
    { sent: 0, skipped: 0, held: 0, rescheduled: 0, retry: 0, failed: 0, uncertain: 0 },
  );
  return { claimed: outcomes.length, ...summary };
}
