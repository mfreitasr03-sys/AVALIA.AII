import { describe, expect, it } from "vitest";
import {
  computeScheduledFor,
  isWithinWindow,
  nextAllowedSendTime,
  parseLocalDateTime,
  startOfLocalDay,
  startOfLocalMonth,
  zonedTimeToUtc,
  type SendWindow,
} from "@/lib/sending/schedule";

const SP: SendWindow = { start: "09:00:00", end: "20:00:00", weekdays: [1, 2, 3, 4, 5, 6], timezone: "America/Sao_Paulo" };
// 2026-12-05 é sábado; 2026-12-06 domingo; 2026-12-07 segunda. São Paulo = UTC-3 (sem horário de verão).
const at = (iso: string) => new Date(iso);

describe("fuso America/Sao_Paulo", () => {
  it("converte hora local em UTC", () => {
    expect(zonedTimeToUtc({ year: 2026, month: 12, day: 5, hour: 14, minute: 30 }, "America/Sao_Paulo").toISOString()).toBe(
      "2026-12-05T17:30:00.000Z",
    );
  });

  it("lê datetime-local no fuso do negócio", () => {
    expect(parseLocalDateTime("2026-12-05T14:30", "America/Sao_Paulo")?.toISOString()).toBe("2026-12-05T17:30:00.000Z");
    expect(parseLocalDateTime("2026-13-05T14:30", "America/Sao_Paulo")).toBeNull();
    expect(parseLocalDateTime("ontem", "America/Sao_Paulo")).toBeNull();
  });

  it("início do mês local (dia 1º às 00:00 em São Paulo)", () => {
    expect(startOfLocalMonth(at("2026-12-01T02:00:00Z"), "America/Sao_Paulo").toISOString()).toBe("2026-11-01T03:00:00.000Z");
    expect(startOfLocalMonth(at("2026-12-15T12:00:00Z"), "America/Sao_Paulo").toISOString()).toBe("2026-12-01T03:00:00.000Z");
  });

  it("meia-noite local", () => {
    expect(startOfLocalDay(at("2026-12-05T02:00:00Z"), "America/Sao_Paulo").toISOString()).toBe("2026-12-04T03:00:00.000Z");
  });
});

describe("janela de envio (RN-08)", () => {
  it("dentro da janela: sábado 14h", () => {
    expect(isWithinWindow(at("2026-12-05T17:00:00Z"), SP)).toBe(true);
  });

  it("20h já está fora (fim exclusivo); 8h59 também", () => {
    expect(isWithinWindow(at("2026-12-05T23:00:00Z"), SP)).toBe(false);
    expect(isWithinWindow(at("2026-12-05T11:59:00Z"), SP)).toBe(false);
  });

  it("domingo está fora", () => {
    expect(isWithinWindow(at("2026-12-06T15:00:00Z"), SP)).toBe(false);
  });

  it("antes das 9h vai para as 9h do mesmo dia", () => {
    expect(nextAllowedSendTime(at("2026-12-04T10:00:00Z"), SP).toISOString()).toBe("2026-12-04T12:00:00.000Z");
  });

  it("sábado 19h30 + 2h pula domingo e vai para segunda 9h", () => {
    expect(computeScheduledFor(at("2026-12-05T22:30:00Z"), 120, SP).toISOString()).toBe("2026-12-07T12:00:00.000Z");
  });

  it("atendimento às 10h + 2h fica às 12h", () => {
    expect(computeScheduledFor(at("2026-12-04T13:00:00Z"), 120, SP).toISOString()).toBe("2026-12-04T15:00:00.000Z");
  });

  it("recusa janela sem dias", () => {
    expect(() => nextAllowedSendTime(new Date(), { ...SP, weekdays: [] })).toThrow();
  });
});
