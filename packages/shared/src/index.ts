// Tipos, enums e constantes de negócio compartilhados entre web e funções.
// Mantenha em sincronia com supabase/migrations e docs/spec.md.

export const PRODUCT_NAME = "Avalia.AI";

/**
 * Planos à venda. Créditos = mensagens por ciclo da assinatura (não acumulam entre ciclos).
 * Pacote adicional: créditos avulsos do próprio plano, válidos por PACK_VALIDITY_DAYS.
 */
export const PLANS = {
  essencial: {
    label: "Essencial",
    priceCents: 2990,
    interval: "month",
    creditsPerCycle: 20,
    pack: { credits: 5, priceCents: 800 },
  },
  profissional: {
    label: "Profissional",
    priceCents: 5990,
    interval: "month",
    creditsPerCycle: 50,
    pack: { credits: 10, priceCents: 1000 },
  },
} as const;
export type Plan = keyof typeof PLANS;
/** Ordem crescente: base para recomendar upgrade. */
export const PLAN_ORDER: readonly Plan[] = ["essencial", "profissional"];

/** Planos antigos: fora de venda, mantidos só para ler assinaturas históricas. */
export const LEGACY_PLANS = {
  monthly: { label: "Mensal (antigo)", priceCents: 2990, interval: "month" },
  annual: { label: "Anual (antigo)", priceCents: 25000, interval: "year" },
} as const;
export type LegacyPlan = keyof typeof LEGACY_PLANS;
/** Valores possíveis de subscriptions.plan (enum plan_t). */
export type SubscriptionPlan = Plan | LegacyPlan;

export const TRIAL = { days: 7, credits: 10 } as const;
export const TRIAL_DAYS = TRIAL.days;
export const PACK_VALIDITY_DAYS = 30;

export const CREDIT_SOURCES = ["trial", "plan_cycle", "pack", "adjustment", "compensation"] as const;
export type CreditSource = (typeof CREDIT_SOURCES)[number];
export const LEDGER_ENTRY_TYPES = ["grant", "consume", "refund", "expire", "revoke", "compensate"] as const;
export type LedgerEntryType = (typeof LEDGER_ENTRY_TYPES)[number];
export const PAYMENT_KINDS = ["subscription", "pack"] as const;
export type PaymentKind = (typeof PAYMENT_KINDS)[number];
export const PAYMENT_STATUSES = ["pending", "overdue", "paid", "failed", "refunded", "canceled"] as const;
export type PaymentStatus = (typeof PAYMENT_STATUSES)[number];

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
  "paused_quota",
  "sending",
  "sent",
  "send_uncertain",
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

/**
 * E12v (validação WhatsApp/Evolution): padrões conservadores de parâmetros que
 * dependem de decisões ainda pendentes de Marlon — NÃO são decisões tomadas.
 * D-8 teto diário, D-9 compensação, D-10 testes/dia, D-11 coorte (primeiro
 * degrau), D-13 tombstone, D-14 SAIR não resolvido. Os valores espelham os
 * padrões das RPCs da migration 20261224000200 e de whatsapp_cohort_config.
 */
export const WHATSAPP_VALIDATION_RULES = {
  pacingSeconds: 60,
  pacingJitterMaxSeconds: 30,
  dailyCapDefault: 50,
  testDailyCapDefault: 5,
  compensationValidityDaysDefault: 180,
  cohortInitialCap: 5,
  tombstoneRetentionDaysDefault: 60,
  unresolvedOptOutRetentionDaysDefault: 7,
  corroborationWindowMinutesDefault: 15,
} as const;

/**
 * Forma canônica de identidade do telefone (E12v §4.6): celular brasileiro
 * antigo de 8 dígitos (começando 6-9) ganha o 9º dígito; fixo (2-5) nunca
 * ganha; estrangeiro fica como veio; implausível vira null. Mesma regra e
 * mesmos vetores da função SQL canonical_phone_br — casamento de SAIR/opt-out
 * acontece dos dois lados, então as duas implementações não podem divergir.
 */
export function canonicalPhoneBR(input: string | null | undefined): string | null {
  const raw = (input ?? "").trim();
  if (!raw) return null;
  let intl = raw.startsWith("+");
  let digits = raw.replace(/\D/g, "");
  if (digits.startsWith("00")) {
    intl = true;
    digits = digits.slice(2);
  }
  if (!digits) return null;

  const subscriber = (ddd: string, sub: string): string | null => {
    if (!/^[1-9][1-9]$/.test(ddd)) return null; // DDD 11-99, sem terminar em 0
    if (sub.length === 9) return sub.startsWith("9") ? `+55${ddd}${sub}` : null;
    if (/^[6-9]/.test(sub)) return `+55${ddd}9${sub}`;
    if (/^[2-5]/.test(sub)) return `+55${ddd}${sub}`;
    return null; // assinante de 8 dígitos começando com 0/1
  };

  // Entrada do dono sem código do país: DDD + assinante (10 ou 11 dígitos).
  if (!intl && (digits.length === 10 || digits.length === 11)) {
    const local = subscriber(digits.slice(0, 2), digits.slice(2));
    if (local) return local;
    // Não fecha como brasileiro local: cai para a leitura estrangeira
    // (ex.: JID de outro país só com dígitos, 11 dígitos começando com 1).
  }

  // Brasileiro com código do país: 55 + DDD + assinante (12 ou 13 dígitos).
  if (digits.startsWith("55") && (digits.length === 12 || digits.length === 13)) {
    return subscriber(digits.slice(2, 4), digits.slice(4));
  }
  if (intl && digits.startsWith("55")) return null; // declarou Brasil, comprimento não fecha

  // Estrangeiro: E.164 como veio, sem inserir/remover dígito.
  if (digits.length >= 8 && digits.length <= 15 && !digits.startsWith("0")) {
    return `+${digits}`;
  }
  return null;
}
