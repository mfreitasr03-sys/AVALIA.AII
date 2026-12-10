// Importação de atendimentos por CSV (T04): nome,whatsapp,data_atendimento,hora_atendimento

import { SEND_RULES } from "@avalia/shared";
import { normalizePhoneBR } from "@/lib/validation";
import { zonedTimeToUtc } from "@/lib/sending/schedule";

import { CSV_MAX_BYTES, CSV_MAX_ROWS } from "@/lib/csv-constants";

export { CSV_MAX_BYTES, CSV_MAX_ROWS, CSV_TEMPLATE } from "@/lib/csv-constants";

export type CsvRow = {
  line: number;
  name: string;
  phone: string;
  servedAt: string; // ISO
  /** RN-07: mais de 72h no momento da importação → entra como skipped_stale */
  stale: boolean;
};

export type CsvPreview = {
  rows: CsvRow[];
  errors: { line: number; reason: string }[];
  duplicates: number;
  fatal?: string;
};

function splitLine(line: string, separator: string): string[] {
  const out: string[] = [];
  let current = "";
  let quoted = false;
  for (let i = 0; i < line.length; i += 1) {
    const char = line[i];
    if (char === '"') {
      if (quoted && line[i + 1] === '"') {
        current += '"';
        i += 1;
      } else {
        quoted = !quoted;
      }
    } else if (char === separator && !quoted) {
      out.push(current.trim());
      current = "";
    } else {
      current += char;
    }
  }
  out.push(current.trim());
  return out;
}

function parseDate(value: string): { year: number; month: number; day: number } | null {
  const br = /^(\d{1,2})\/(\d{1,2})\/(\d{4})$/.exec(value);
  const iso = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(value);
  const [day, month, year] = br
    ? [Number(br[1]), Number(br[2]), Number(br[3])]
    : iso
      ? [Number(iso[3]), Number(iso[2]), Number(iso[1])]
      : [NaN, NaN, NaN];
  if (!year || !month || !day || month > 12 || day > 31) return null;
  const check = new Date(Date.UTC(year, month - 1, day));
  if (check.getUTCMonth() !== month - 1) return null; // 31/02 etc.
  return { year, month, day };
}

function parseTime(value: string, fallback: string): { hour: number; minute: number } | null {
  const source = value || fallback;
  const match = /^(\d{1,2}):(\d{2})/.exec(source);
  if (!match) return null;
  const hour = Number(match[1]);
  const minute = Number(match[2]);
  if (hour > 23 || minute > 59) return null;
  return { hour, minute };
}

export function parseAppointmentsCsv(
  text: string,
  options: { timezone: string; defaultTime: string; now: Date },
): CsvPreview {
  if (new TextEncoder().encode(text).length > CSV_MAX_BYTES) {
    return { rows: [], errors: [], duplicates: 0, fatal: "Arquivo maior que 1 MB." };
  }
  const lines = text.replace(/^﻿/, "").split(/\r?\n/);
  const header = lines[0] ?? "";
  const separator = header.includes(";") ? ";" : ",";
  const columns = splitLine(header, separator).map((c) => c.toLowerCase());
  const idx = {
    name: columns.indexOf("nome"),
    phone: columns.indexOf("whatsapp"),
    date: columns.indexOf("data_atendimento"),
    time: columns.indexOf("hora_atendimento"),
  };
  if (idx.name < 0 || idx.phone < 0 || idx.date < 0) {
    return {
      rows: [],
      errors: [],
      duplicates: 0,
      fatal: "Cabeçalho inválido. Use: nome,whatsapp,data_atendimento,hora_atendimento",
    };
  }

  const dataLines = lines.slice(1).map((l, i) => ({ text: l, line: i + 2 })).filter((l) => l.text.trim() !== "");
  if (dataLines.length > CSV_MAX_ROWS) {
    return { rows: [], errors: [], duplicates: 0, fatal: `Máximo de ${CSV_MAX_ROWS} linhas por arquivo.` };
  }

  const rows: CsvRow[] = [];
  const errors: CsvPreview["errors"] = [];
  const seen = new Set<string>();
  let duplicates = 0;
  const staleMs = SEND_RULES.staleAfterHours * 3_600_000;

  for (const { text: raw, line } of dataLines) {
    const cells = splitLine(raw, separator);
    const name = cells[idx.name] ?? "";
    if (name.length < 2 || name.length > 60) {
      errors.push({ line, reason: "Nome deve ter de 2 a 60 caracteres." });
      continue;
    }
    const phone = normalizePhoneBR(cells[idx.phone] ?? "");
    if (!phone) {
      errors.push({ line, reason: "WhatsApp inválido." });
      continue;
    }
    const date = parseDate(cells[idx.date] ?? "");
    if (!date) {
      errors.push({ line, reason: "Data inválida. Use DD/MM/AAAA." });
      continue;
    }
    const time = parseTime(idx.time >= 0 ? (cells[idx.time] ?? "") : "", options.defaultTime);
    if (!time) {
      errors.push({ line, reason: "Hora inválida. Use HH:MM." });
      continue;
    }
    const servedAt = zonedTimeToUtc({ ...date, ...time }, options.timezone);
    if (servedAt.getTime() > options.now.getTime() + 3_600_000) {
      errors.push({ line, reason: "Atendimento no futuro." });
      continue;
    }
    if (seen.has(phone)) {
      duplicates += 1;
      continue;
    }
    seen.add(phone);
    rows.push({
      line,
      name,
      phone,
      servedAt: servedAt.toISOString(),
      stale: options.now.getTime() - servedAt.getTime() > staleMs,
    });
  }
  return { rows, errors, duplicates };
}
