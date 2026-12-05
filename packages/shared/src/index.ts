// Tipos, enums e constantes de negócio compartilhados entre web e funções.
// Mantenha em sincronia com supabase/migrations e docs/spec.md.

export const PRODUCT_NAME = "Anota.Ai";

export const PLANS = {
  monthly: { label: "Mensal", priceCents: 2990, interval: "month" },
  annual: { label: "Anual", priceCents: 25000, interval: "year" },
} as const;
export type Plan = keyof typeof PLANS;

export const TRIAL_DAYS = 7;

export const SEND_RULES = {
  /** RN-08: tempo de espera entre atendimento e envio */
  delayMinutes: { default: 120, min: 60, max: 2880 },
  /** RN-08: janela padrão de envio, no fuso do negócio */
  sendWindow: { start: "09:00", end: "20:00", weekdays: [1, 2, 3, 4, 5, 6] },
  /** RN-09: intervalo mínimo entre pedidos ao mesmo telefone */
  duplicateWindowDays: 30,
  /** RN-11: ritmo anti-bloqueio por número */
  pacingSeconds: { min: 20, max: 45 },
  maxPerNumberPerDay: 150,
  /** RN-18: limite mensal por conta */
  monthlySendLimit: 500,
  monthlyLimitWarningRatio: 0.9,
  /** RN-07 / RN-14: atraso máximo antes de descartar */
  staleAfterHours: 72,
  /** RN-13: novas tentativas após falha, em minutos */
  retryDelaysMinutes: [5, 30, 120],
} as const;

export const TEMPLATE_VARIABLES = ["{nome_cliente}", "{nome_negocio}", "{link_avaliacao}"] as const;
export const TEMPLATE_MAX_LENGTH = 600;
export const OPT_OUT_FOOTER = "Para não receber mais mensagens, responda SAIR.";
/** RN-12: palavras que descadastram (comparar sem acento e sem diferenciar maiúsculas) */
export const OPT_OUT_KEYWORDS = ["sair", "parar", "stop"] as const;

export const SEGMENTS = ["salao", "barbearia", "estetica", "odontologia", "outro"] as const;
export type Segment = (typeof SEGMENTS)[number];

export const CONSENT_SOURCES = ["manual", "csv_declaration", "test"] as const;
export type ConsentSource = (typeof CONSENT_SOURCES)[number];

export const MESSAGE_STATUSES = [
  "scheduled",
  "waiting_connection",
  "paused_billing",
  "sending",
  "sent",
  "failed",
  "canceled",
  "skipped_duplicate",
  "skipped_opt_out",
  "skipped_stale",
  "skipped_no_consent",
  "skipped_quota",
] as const;
export type MessageStatus = (typeof MESSAGE_STATUSES)[number];

export const SUBSCRIPTION_STATUSES = ["trialing", "active", "past_due", "expired", "canceled"] as const;
export type SubscriptionStatus = (typeof SUBSCRIPTION_STATUSES)[number];

/** RN-16: status em que o envio é permitido */
export const SENDING_ALLOWED: readonly SubscriptionStatus[] = ["trialing", "active", "past_due"];

export const WHATSAPP_STATUSES = ["pending_qr", "connected", "disconnected", "error", "banned"] as const;
export type WhatsappStatus = (typeof WHATSAPP_STATUSES)[number];
