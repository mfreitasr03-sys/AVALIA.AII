// Cálculo de horário de envio no fuso do negócio (RN-08). Sem dependências: usa Intl.

export type SendWindow = {
  /** "09:00" ou "09:00:00" */
  start: string;
  /** "20:00" ou "20:00:00" (exclusivo) */
  end: string;
  /** 0 = domingo ... 6 = sábado */
  weekdays: readonly number[];
  timezone: string;
};

type ZonedParts = { year: number; month: number; day: number; hour: number; minute: number; weekday: number };

const WEEKDAY_INDEX: Record<string, number> = { Sun: 0, Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6 };
const MINUTE = 60_000;

function zonedParts(date: Date, timezone: string): ZonedParts {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: timezone,
    year: "numeric",
    month: "numeric",
    day: "numeric",
    hour: "numeric",
    minute: "numeric",
    weekday: "short",
    hourCycle: "h23",
  }).formatToParts(date);
  const get = (type: Intl.DateTimeFormatPartTypes): string => parts.find((p) => p.type === type)?.value ?? "";
  return {
    year: Number(get("year")),
    month: Number(get("month")),
    day: Number(get("day")),
    hour: Number(get("hour")),
    minute: Number(get("minute")),
    weekday: WEEKDAY_INDEX[get("weekday")] ?? 0,
  };
}

/** Diferença (ms) entre o relógio local do fuso e o UTC naquele instante. */
function offsetMs(date: Date, timezone: string): number {
  const p = zonedParts(date, timezone);
  const asUtc = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute);
  return asUtc - Math.floor(date.getTime() / MINUTE) * MINUTE;
}

/** Converte data/hora local do fuso em instante UTC. */
export function zonedTimeToUtc(
  local: { year: number; month: number; day: number; hour: number; minute: number },
  timezone: string,
): Date {
  const guess = Date.UTC(local.year, local.month - 1, local.day, local.hour, local.minute);
  const first = guess - offsetMs(new Date(guess), timezone);
  // Segunda passada corrige mudanças de horário de verão entre o palpite e o resultado.
  return new Date(guess - offsetMs(new Date(first), timezone));
}

/** "2026-12-05T14:30" (datetime-local) interpretado no fuso do negócio. */
export function parseLocalDateTime(value: string, timezone: string): Date | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})/.exec(value);
  if (!match) return null;
  const [, y, mo, d, h, mi] = match.map(Number) as [number, number, number, number, number, number];
  if (mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || mi > 59) return null;
  return zonedTimeToUtc({ year: y, month: mo, day: d, hour: h, minute: mi }, timezone);
}

function toMinutes(hhmm: string): number {
  const [h = "0", m = "0"] = hhmm.split(":");
  return Number(h) * 60 + Number(m);
}

export function isWithinWindow(date: Date, window: SendWindow): boolean {
  const p = zonedParts(date, window.timezone);
  const minutes = p.hour * 60 + p.minute;
  return window.weekdays.includes(p.weekday) && minutes >= toMinutes(window.start) && minutes < toMinutes(window.end);
}

/** Primeiro instante permitido a partir de `date` (o próprio `date`, se já estiver na janela). */
export function nextAllowedSendTime(date: Date, window: SendWindow): Date {
  if (window.weekdays.length === 0) throw new Error("Janela de envio sem dias permitidos");
  const startMin = toMinutes(window.start);
  let candidate = date;

  for (let i = 0; i < 8; i += 1) {
    if (isWithinWindow(candidate, window)) return candidate;
    const p = zonedParts(candidate, window.timezone);
    const minutes = p.hour * 60 + p.minute;
    const sameDayStart =
      window.weekdays.includes(p.weekday) && minutes < startMin
        ? { year: p.year, month: p.month, day: p.day }
        : (() => {
            const next = new Date(Date.UTC(p.year, p.month - 1, p.day + 1));
            return { year: next.getUTCFullYear(), month: next.getUTCMonth() + 1, day: next.getUTCDate() };
          })();
    candidate = zonedTimeToUtc(
      { ...sameDayStart, hour: Math.floor(startMin / 60), minute: startMin % 60 },
      window.timezone,
    );
  }
  return candidate;
}

/** RN-08: horário de envio = atendimento + espera, empurrado para a próxima janela permitida. */
export function computeScheduledFor(servedAt: Date, delayMinutes: number, window: SendWindow): Date {
  return nextAllowedSendTime(new Date(servedAt.getTime() + delayMinutes * MINUTE), window);
}

/** Início do dia (00:00) e do mês no fuso do negócio, para limites diário e mensal. */
export function startOfLocalDay(date: Date, timezone: string): Date {
  const p = zonedParts(date, timezone);
  return zonedTimeToUtc({ year: p.year, month: p.month, day: p.day, hour: 0, minute: 0 }, timezone);
}

/** 00:00 do dia 1º do mês corrente no fuso do negócio. */
export function startOfLocalMonth(date: Date, timezone: string): Date {
  const p = zonedParts(date, timezone);
  return zonedTimeToUtc({ year: p.year, month: p.month, day: 1, hour: 0, minute: 0 }, timezone);
}
