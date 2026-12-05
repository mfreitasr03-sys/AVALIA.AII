import { describe, expect, it } from "vitest";
import { parseAppointmentsCsv } from "@/lib/csv";
import { hashIp, isBotUserAgent, withUtm } from "@/lib/clicks";

const opts = { timezone: "America/Sao_Paulo", defaultTime: "18:00", now: new Date("2026-12-05T20:00:00Z") };

describe("importação CSV", () => {
  it("lê vírgula, aspas, datas BR e ISO, hora opcional (RN-06) e marca atrasados (RN-07)", () => {
    const csv = [
      "nome,whatsapp,data_atendimento,hora_atendimento",
      'Ana Souza,"(21) 99999-1234",05/12/2026,14:30',
      "Bruno,21988887777,2026-12-05,",
      "Carla,21977776666,01/12/2026,10:00",
    ].join("\n");
    const result = parseAppointmentsCsv(csv, opts);
    expect(result.errors).toEqual([]);
    expect(result.rows).toEqual([
      { line: 2, name: "Ana Souza", phone: "+5521999991234", servedAt: "2026-12-05T17:30:00.000Z", stale: false },
      { line: 3, name: "Bruno", phone: "+5521988887777", servedAt: "2026-12-05T21:00:00.000Z", stale: false },
      { line: 4, name: "Carla", phone: "+5521977776666", servedAt: "2026-12-01T13:00:00.000Z", stale: true },
    ]);
  });

  it("aceita ponto e vírgula, aponta erros por linha e conta duplicados", () => {
    const csv = [
      "nome;whatsapp;data_atendimento",
      "Ana;21999991234;05/12/2026",
      "Ana de novo;(21) 99999-1234;05/12/2026",
      "X;21999990000;05/12/2026",
      "Dani;123;05/12/2026",
      "Edu;21966665555;31/02/2026",
      "Fabi;21955554444;31/12/2026",
    ].join("\r\n");
    const result = parseAppointmentsCsv(csv, opts);
    expect(result.rows.map((r) => r.name)).toEqual(["Ana"]);
    expect(result.duplicates).toBe(1);
    expect(result.errors).toEqual([
      { line: 4, reason: "Nome deve ter de 2 a 60 caracteres." },
      { line: 5, reason: "WhatsApp inválido." },
      { line: 6, reason: "Data inválida. Use DD/MM/AAAA." },
      { line: 7, reason: "Atendimento no futuro." },
    ]);
  });

  it("recusa cabeçalho errado e arquivos grandes", () => {
    expect(parseAppointmentsCsv("name,phone\nAna,1", opts).fatal).toMatch(/Cabeçalho/);
    const big = `nome,whatsapp,data_atendimento\n${"Ana,21999991234,05/12/2026\n".repeat(501)}`;
    expect(parseAppointmentsCsv(big, opts).fatal).toMatch(/500 linhas/);
  });
});

describe("cliques (RN-10)", () => {
  it("pré-visualizadores não contam", () => {
    expect(isBotUserAgent("WhatsApp/2.23.20.0 A")).toBe(true);
    expect(isBotUserAgent("facebookexternalhit/1.1")).toBe(true);
    expect(isBotUserAgent(null)).toBe(true);
    expect(isBotUserAgent("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148")).toBe(false);
  });

  it("acrescenta UTM sem perder o placeid", () => {
    const url = new URL(withUtm("https://search.google.com/local/writereview?placeid=ChIJabc"));
    expect(url.searchParams.get("placeid")).toBe("ChIJabc");
    expect(url.searchParams.get("utm_source")).toBe("whatsapp");
    expect(url.searchParams.get("utm_campaign")).toBe("pedido_avaliacao");
  });

  it("IP vira hash com sal; sem sal não guarda nada", () => {
    expect(hashIp("1.2.3.4", "sal")).toMatch(/^[a-f0-9]{64}$/);
    expect(hashIp("1.2.3.4", "sal")).not.toBe(hashIp("1.2.3.4", "outro"));
    expect(hashIp("1.2.3.4", undefined)).toBeNull();
  });
});
