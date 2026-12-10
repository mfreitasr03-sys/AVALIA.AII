import { randomInt } from "node:crypto";
import { OPT_OUT_FOOTER } from "@avalia/shared";

const TOKEN_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";

/** Token do link curto: 8 caracteres alfanuméricos aleatórios (criptográficos). */
export function generateMessageToken(): string {
  let token = "";
  for (let i = 0; i < 8; i += 1) token += TOKEN_ALPHABET[randomInt(TOKEN_ALPHABET.length)];
  return token;
}

/** "ana maria souza" → "Ana" */
export function firstName(fullName: string): string {
  const first = fullName.trim().split(/\s+/)[0] ?? "";
  return first ? first.charAt(0).toLocaleUpperCase("pt-BR") + first.slice(1).toLocaleLowerCase("pt-BR") : "";
}

export function buildShortLink(base: string, token: string): string {
  return `${base.replace(/\/+$/, "")}/r/${token}`;
}

/** Texto final enviado ao cliente. Não é armazenado (LGPD): só o template_id fica registrado. */
export function renderMessage(
  template: string,
  data: { customerName: string; businessName: string; link: string },
): string {
  const body = template
    .replaceAll("{nome_cliente}", firstName(data.customerName))
    .replaceAll("{nome_negocio}", data.businessName)
    .replaceAll("{link_avaliacao}", data.link)
    .trim();
  return `${body}\n\n${OPT_OUT_FOOTER}`;
}

/** E.164 → só dígitos, formato que a Z-API espera ("+5521999991234" → "5521999991234"). */
export function toZapiPhone(e164: string): string {
  return e164.replace(/\D/g, "");
}
