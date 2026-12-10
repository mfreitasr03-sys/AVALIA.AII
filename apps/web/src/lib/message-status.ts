import type { MessageStatus } from "@avalia/shared";

export type StatusTone = "neutral" | "success" | "warning" | "danger" | "info";

type MessageLike = {
  status: MessageStatus;
  scheduled_for: string;
  first_clicked_at: string | null;
  read_at: string | null;
  delivered_at: string | null;
};

const BASE: Record<MessageStatus, { label: string; tone: StatusTone }> = {
  scheduled: { label: "Agendado", tone: "info" },
  waiting_connection: { label: "Aguardando WhatsApp", tone: "warning" },
  paused_billing: { label: "Pausado (assinatura)", tone: "warning" },
  paused_quota: { label: "Pausado (sem créditos)", tone: "warning" },
  send_uncertain: { label: "Envio incerto", tone: "warning" },
  sending: { label: "Enviando", tone: "info" },
  sent: { label: "Enviado", tone: "success" },
  failed: { label: "Falhou", tone: "danger" },
  canceled: { label: "Cancelado", tone: "neutral" },
  skipped_duplicate: { label: "Não enviado: já recebeu em 30 dias", tone: "neutral" },
  skipped_opt_out: { label: "Não enviado: pediu para sair", tone: "neutral" },
  skipped_stale: { label: "Não enviado: atraso maior que 72h", tone: "neutral" },
  skipped_no_consent: { label: "Não enviado: sem consentimento", tone: "warning" },
  skipped_quota: { label: "Não enviado: limite do mês", tone: "danger" },
};

/** Rótulo único por linha: o passo mais avançado (clicou > lido > entregue > enviado). */
export function messageStatusLabel(message: MessageLike): { label: string; tone: StatusTone } {
  if (message.first_clicked_at) return { label: "Clicou no link", tone: "success" };
  if (message.status === "sent") {
    if (message.read_at) return { label: "Lido", tone: "success" };
    if (message.delivered_at) return { label: "Entregue", tone: "success" };
  }
  return BASE[message.status];
}

/** Mensagens em que "Disparar agora" faz sentido. */
export const MANUAL_SEND_STATUSES: readonly MessageStatus[] = [
  "scheduled",
  "waiting_connection",
  "paused_billing",
  "paused_quota",
  "failed",
  "skipped_quota",
];
/** Envio incerto: reenvio só com confirmação explícita do dono (pode duplicar). */
export const UNCERTAIN_STATUSES: readonly MessageStatus[] = ["send_uncertain"];
export const CANCELABLE_STATUSES: readonly MessageStatus[] = ["scheduled", "waiting_connection", "paused_billing", "paused_quota"];
