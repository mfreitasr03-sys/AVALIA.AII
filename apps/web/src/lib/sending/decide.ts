// Decide o que fazer com uma mensagem vencida, na ordem da spec §5:
// consentimento → opt-out → duplicidade → atraso → assinatura → créditos (RN-19) → limite mensal →
// conexão → janela → limite diário.
// Função pura: o worker busca os dados, chama decideMessage e aplica o resultado.

import { SEND_RULES, SENDING_ALLOWED, type MessageStatus, type SubscriptionStatus, type WhatsappStatus } from "@avalia/shared";
import { isWithinWindow, nextAllowedSendTime, startOfLocalDay, type SendWindow } from "./schedule";

export type DecisionInput = {
  now: Date;
  /** Atendimento + espera configurada: base para saber se o pedido ficou velho (RN-14). */
  dueAt: Date;
  hasConsent: boolean;
  optedOut: boolean;
  /** Já houve pedido enviado ao mesmo telefone neste negócio nos últimos 30 dias (RN-09). */
  sentRecentlyToSamePhone: boolean;
  subscriptionStatus: SubscriptionStatus | null;
  /** Fim do teste grátis: trial vencido não envia, mesmo antes do job mudar o status. */
  trialEndsAt: Date | null;
  /** Créditos utilizáveis agora (RN-19). A reserva atômica no envio confirma. */
  availableCredits: number;
  /**
   * Créditos utilizáveis só de pacotes (C4d): o pacote tem validade própria (30 dias) e vale em
   * qualquer status da assinatura (credit_grant_eligible no banco). É o que permite enviar em
   * expired/canceled mesmo com a assinatura encerrada — sem pacote, esses status seguem barrados.
   */
  packCredits: number;
  sentThisMonth: number;
  monthlyLimit: number;
  sentToday: number;
  connectionStatus: WhatsappStatus | null;
  hasReviewUrl: boolean;
  hasTemplate: boolean;
  window: SendWindow;
  /** "Disparar agora" do dono: ignora atraso (a mensagem pode ser antiga de propósito). */
  manual?: boolean;
};

export type Decision =
  | { kind: "send" }
  | { kind: "skip"; status: Extract<MessageStatus, `skipped_${string}`>; reason: string }
  | { kind: "hold"; status: "waiting_connection" | "paused_billing" | "paused_quota"; reason: string }
  | { kind: "reschedule"; at: Date; reason: string }
  | { kind: "fail"; reason: string };

const HOUR = 3_600_000;

export const QUOTA_REASON = "Sem créditos disponíveis. Compre um pacote ou aguarde o próximo ciclo.";

export function decideMessage(input: DecisionInput): Decision {
  if (!input.hasConsent) {
    return { kind: "skip", status: "skipped_no_consent", reason: "Cliente sem consentimento LGPD registrado." };
  }
  if (input.optedOut) {
    return { kind: "skip", status: "skipped_opt_out", reason: "Cliente pediu para não receber mensagens." };
  }
  if (input.sentRecentlyToSamePhone) {
    return {
      kind: "skip",
      status: "skipped_duplicate",
      reason: `Este cliente já recebeu um pedido nos últimos ${SEND_RULES.duplicateWindowDays} dias.`,
    };
  }
  if (!input.manual && input.now.getTime() - input.dueAt.getTime() > SEND_RULES.staleAfterHours * HOUR) {
    return {
      kind: "skip",
      status: "skipped_stale",
      reason: `Pedido com mais de ${SEND_RULES.staleAfterHours}h de atraso não é enviado.`,
    };
  }
  if (!input.subscriptionStatus || !SENDING_ALLOWED.includes(input.subscriptionStatus)) {
    // C4d: em expired/canceled, pacote válido e com saldo destrava o envio (a reserva atômica
    // confirma a origem: reserve_credit consome trial/ciclo antes de pacote, e nesses status só
    // o pacote é elegível). Sem pacote, continua paused_billing (RN-16).
    const packUnlocks = (input.subscriptionStatus === "expired" || input.subscriptionStatus === "canceled") && input.packCredits > 0;
    if (!packUnlocks) {
      return { kind: "hold", status: "paused_billing", reason: "Teste grátis encerrado ou assinatura inativa." };
    }
  }
  if (input.subscriptionStatus === "trialing" && (!input.trialEndsAt || input.trialEndsAt.getTime() <= input.now.getTime())) {
    return { kind: "hold", status: "paused_billing", reason: "Teste grátis encerrado ou assinatura inativa." };
  }
  if (input.availableCredits <= 0) {
    return { kind: "hold", status: "paused_quota", reason: QUOTA_REASON };
  }
  if (input.sentThisMonth >= input.monthlyLimit) {
    return {
      kind: "skip",
      status: "skipped_quota",
      reason: `Limite de ${input.monthlyLimit} envios do mês atingido. Os envios voltam no dia 1º.`,
    };
  }
  if (input.connectionStatus !== "connected") {
    return { kind: "hold", status: "waiting_connection", reason: "WhatsApp do negócio não está conectado." };
  }
  if (!input.hasReviewUrl) {
    return { kind: "fail", reason: "Link do Google não configurado." };
  }
  if (!input.hasTemplate) {
    return { kind: "fail", reason: "Mensagem (template) não configurada." };
  }
  if (!isWithinWindow(input.now, input.window)) {
    return {
      kind: "reschedule",
      at: nextAllowedSendTime(input.now, input.window),
      reason: "Fora do horário de envio.",
    };
  }
  if (input.sentToday >= SEND_RULES.maxPerNumberPerDay) {
    // Próxima abertura da janela a partir da meia-noite de amanhã (no fuso do negócio).
    const tomorrow = startOfLocalDay(new Date(input.now.getTime() + 24 * HOUR), input.window.timezone);
    return {
      kind: "reschedule",
      at: nextAllowedSendTime(tomorrow, input.window),
      reason: `Limite de ${SEND_RULES.maxPerNumberPerDay} envios por dia atingido.`,
    };
  }
  return { kind: "send" };
}

// ---------------------------------------------------------------------------
// Falha no envio (RN-13)
// ---------------------------------------------------------------------------

export type SendErrorKind = "not_connected" | "auth" | "invalid_phone" | "transient";

/**
 * Resultado da chamada de envio:
 * - confirmada (uncertain = false): a Z-API respondeu recusando; a mensagem NÃO foi aceita.
 * - incerta (uncertain = true): sem resposta conclusiva (rede, timeout, 5xx, resposta ilegível);
 *   a mensagem pode ter saído. Não reenvia sozinho nem devolve o crédito.
 */
export const UNCERTAIN_SEND_REASON =
  "Envio incerto: a mensagem pode ter sido entregue. Confira no WhatsApp antes de reenviar.";

export type FailureOutcome =
  | { kind: "retry"; at: Date; attempts: number; reason: string }
  | { kind: "fail"; attempts: number; reason: string }
  | { kind: "hold"; status: "waiting_connection"; attempts: number; reason: string }
  /** Pode ter sido aceito: vira send_uncertain; sem nova tentativa nem devolução de crédito. */
  | { kind: "uncertain"; attempts: number; reason: string };

/** `attemptsBefore` = tentativas antes desta. Até 3 novas tentativas: +5 min, +30 min, +2 h. */
export function afterSendFailure(
  now: Date,
  attemptsBefore: number,
  error: { kind: SendErrorKind; message: string; uncertain?: boolean },
): FailureOutcome {
  const attempts = attemptsBefore + 1;
  if (error.uncertain) {
    return { kind: "uncertain", attempts, reason: UNCERTAIN_SEND_REASON };
  }
  if (error.kind === "not_connected" || error.kind === "auth") {
    return {
      kind: "hold",
      status: "waiting_connection",
      attempts: attemptsBefore,
      reason: "WhatsApp desconectado durante o envio.",
    };
  }
  if (error.kind === "invalid_phone") {
    return { kind: "fail", attempts, reason: "Número sem WhatsApp ou inválido." };
  }
  const delay = SEND_RULES.retryDelaysMinutes[attempts - 1];
  if (delay === undefined) {
    return { kind: "fail", attempts, reason: `Falhou após ${attempts} tentativas: ${error.message}` };
  }
  return { kind: "retry", attempts, at: new Date(now.getTime() + delay * 60_000), reason: error.message };
}
