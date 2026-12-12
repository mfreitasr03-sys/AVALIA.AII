import { z } from "zod";
import { parsePhoneNumberFromString } from "libphonenumber-js";
import { canonicalPhoneBR, TEMPLATE_MAX_LENGTH } from "@avalia/shared";
import { ONBOARDING_SEGMENTS } from "@/lib/onboarding";

// ---------------------------------------------------------------------------
// Telefone
// ---------------------------------------------------------------------------

export { canonicalPhoneBR };

/**
 * Normaliza um telefone brasileiro para E.164 canônico (+5521999999999):
 * celular digitado no formato antigo de 8 dígitos ganha o 9º dígito, para o
 * cadastro casar com o SAIR venha ele com ou sem o 9 (E12v §4.6).
 * Devolve null se for inválido.
 */
export function normalizePhoneBR(input: string): string | null {
  const phone = parsePhoneNumberFromString(input.trim(), "BR");
  if (!phone || !phone.isValid()) return null;
  return canonicalPhoneBR(phone.number);
}

const phoneField = z
  .string()
  .trim()
  .min(1, "Informe o telefone com DDD.")
  .transform((value, ctx) => {
    const e164 = normalizePhoneBR(value);
    if (!e164) {
      ctx.addIssue({ code: "custom", message: "Telefone inválido. Use DDD + número, ex.: (21) 99999-1234." });
      return z.NEVER;
    }
    return e164;
  });

// ---------------------------------------------------------------------------
// Link do Google
// ---------------------------------------------------------------------------

const GOOGLE_HOSTS = ["google.com", "google.com.br"];
const GOOGLE_SHORT_HOSTS = ["g.page", "maps.app.goo.gl", "goo.gl", "g.co"];

export type GoogleReviewLink = { reviewUrl: string; placeId: string | null };

/**
 * Valida um link do Google Meu Negócio / Google Maps.
 * Se o link trouxer o place_id, devolve o link direto de avaliação; senão, guarda o link como veio (RN-02).
 */
export function parseGoogleReviewLink(raw: string): GoogleReviewLink | null {
  let url: URL;
  try {
    url = new URL(raw.trim());
  } catch {
    return null;
  }
  if (url.protocol !== "https:") return null;

  const host = url.hostname.toLowerCase();
  const isGoogle =
    GOOGLE_HOSTS.some((domain) => host === domain || host.endsWith(`.${domain}`)) ||
    GOOGLE_SHORT_HOSTS.includes(host);
  if (!isGoogle) return null;

  const placeId = url.searchParams.get("placeid") ?? url.searchParams.get("place_id");
  if (placeId && /^[A-Za-z0-9_-]{10,}$/.test(placeId)) {
    return {
      reviewUrl: `https://search.google.com/local/writereview?placeid=${placeId}`,
      placeId,
    };
  }
  return { reviewUrl: url.toString(), placeId: null };
}

// ---------------------------------------------------------------------------
// Formulários
// ---------------------------------------------------------------------------

export const signUpSchema = z.object({
  fullName: z.string().trim().min(2, "Informe seu nome.").max(80, "Use até 80 caracteres."),
  email: z.string().trim().toLowerCase().pipe(z.email("E-mail inválido.")),
  password: z.string().min(8, "A senha precisa ter pelo menos 8 caracteres.").max(72, "Use até 72 caracteres."),
  whatsapp: phoneField,
  terms: z.literal("on", { message: "Você precisa aceitar os Termos de Uso e a Política de Privacidade." }),
});

export const signInSchema = z.object({
  email: z.string().trim().toLowerCase().pipe(z.email("E-mail inválido.")),
  password: z.string().min(1, "Informe a senha."),
});

export const businessStepSchema = z.object({
  name: z.string().trim().min(2, "Informe o nome do negócio.").max(60, "Use até 60 caracteres."),
  segment: z.enum(ONBOARDING_SEGMENTS, { message: "Escolha o tipo do negócio." }),
  phone: phoneField,
});

export const googleStepSchema = z.object({
  googleUrl: z
    .string()
    .trim()
    .min(1, "Cole o link do seu perfil no Google.")
    .transform((value, ctx) => {
      const parsed = parseGoogleReviewLink(value);
      if (!parsed) {
        ctx.addIssue({
          code: "custom",
          message: "Link inválido. Use um link https do Google Maps ou do Google Meu Negócio.",
        });
        return z.NEVER;
      }
      return parsed;
    }),
});

export const templateStepSchema = z.object({
  body: z
    .string()
    .trim()
    .min(20, "A mensagem está curta demais.")
    .max(TEMPLATE_MAX_LENGTH, `Use até ${TEMPLATE_MAX_LENGTH} caracteres.`)
    .refine((value) => value.includes("{link_avaliacao}"), {
      message: "A mensagem precisa conter {link_avaliacao}.",
    }),
});

const timeField = z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/, "Use o formato HH:MM.");

export const messageSettingsSchema = z
  .object({
    body: templateStepSchema.shape.body,
    delayHours: z.coerce
      .number({ message: "Informe as horas." })
      .int("Use horas inteiras.")
      .min(1, "Mínimo de 1 hora.")
      .max(48, "Máximo de 48 horas."),
    windowStart: timeField,
    windowEnd: timeField,
  })
  .refine((v) => v.windowStart < v.windowEnd, {
    message: "O horário final precisa ser depois do inicial.",
    path: ["windowEnd"],
  });

export const appointmentSchema = z.object({
  name: z.string().trim().min(2, "Informe o nome do cliente.").max(60, "Use até 60 caracteres."),
  phone: phoneField,
  servedAt: z.string().min(1, "Informe a data e a hora do atendimento."),
  consent: z.literal("on").optional(),
});

export const whatsappStepSchema = z.object({
  instanceId: z
    .string()
    .trim()
    .regex(/^[A-Za-z0-9_-]{8,64}$/, "ID da instância inválido. Copie exatamente como aparece no painel da Z-API."),
  token: z
    .string()
    .trim()
    .regex(/^[A-Za-z0-9_-]{8,255}$/, "Token inválido. Copie exatamente como aparece no painel da Z-API."),
});

// ---------------------------------------------------------------------------
// Utilitários para Server Actions
// ---------------------------------------------------------------------------

export type FormState = {
  error?: string;
  fieldErrors?: Partial<Record<string, string>>;
  success?: string;
};

/** Converte FormData em objeto de strings (ignora arquivos). */
export function formDataToObject(formData: FormData): Record<string, string> {
  const out: Record<string, string> = {};
  formData.forEach((value, key) => {
    if (typeof value === "string") out[key] = value;
  });
  return out;
}

/** Primeiro erro de cada campo, no formato usado pelos formulários. */
export function fieldErrorsFrom(error: z.ZodError): Partial<Record<string, string>> {
  const out: Partial<Record<string, string>> = {};
  for (const issue of error.issues) {
    const key = String(issue.path[0] ?? "form");
    if (!out[key]) out[key] = issue.message;
  }
  return out;
}
