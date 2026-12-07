import { describe, expect, it } from "vitest";
import { afterSendFailure, decideMessage, type DecisionInput } from "@/lib/sending/decide";

const base: DecisionInput = {
  now: new Date("2026-12-04T15:00:00Z"), // sexta 12h em São Paulo
  dueAt: new Date("2026-12-04T15:00:00Z"),
  hasConsent: true,
  optedOut: false,
  sentRecentlyToSamePhone: false,
  subscriptionStatus: "trialing",
  trialEndsAt: new Date("2026-12-08T15:00:00Z"),
  availableCredits: 5,
  packCredits: 0,
  sentThisMonth: 10,
  monthlyLimit: 500,
  sentToday: 3,
  connectionStatus: "connected",
  hasReviewUrl: true,
  hasTemplate: true,
  window: { start: "09:00", end: "20:00", weekdays: [1, 2, 3, 4, 5, 6], timezone: "America/Sao_Paulo" },
};

describe("decideMessage (ordem da spec §5)", () => {
  it("envia quando tudo está ok", () => {
    expect(decideMessage(base)).toEqual({ kind: "send" });
  });

  it("RN-17: sem consentimento não envia", () => {
    expect(decideMessage({ ...base, hasConsent: false })).toMatchObject({ kind: "skip", status: "skipped_no_consent" });
  });

  it("RN-12: opt-out não envia (e vem antes da assinatura)", () => {
    expect(decideMessage({ ...base, optedOut: true, subscriptionStatus: "expired" })).toMatchObject({
      status: "skipped_opt_out",
    });
  });

  it("RN-09: mesmo telefone em 30 dias", () => {
    expect(decideMessage({ ...base, sentRecentlyToSamePhone: true })).toMatchObject({ status: "skipped_duplicate" });
  });

  it("RN-14: mais de 72h de atraso descarta, exceto no disparo manual", () => {
    const old = { ...base, dueAt: new Date("2026-11-30T15:00:00Z") };
    expect(decideMessage(old)).toMatchObject({ status: "skipped_stale" });
    expect(decideMessage({ ...old, manual: true })).toEqual({ kind: "send" });
  });

  it("RN-16: assinatura expirada pausa (active e past_due enviam)", () => {
    expect(decideMessage({ ...base, subscriptionStatus: "expired" })).toMatchObject({ kind: "hold", status: "paused_billing" });
    expect(decideMessage({ ...base, subscriptionStatus: "canceled" })).toMatchObject({ status: "paused_billing" });
    expect(decideMessage({ ...base, subscriptionStatus: null })).toMatchObject({ status: "paused_billing" });
    expect(decideMessage({ ...base, subscriptionStatus: "active" })).toEqual({ kind: "send" });
    expect(decideMessage({ ...base, subscriptionStatus: "past_due" })).toEqual({ kind: "send" });
  });

  it("RN-18: limite de 500/mês bloqueia com mensagem clara", () => {
    const decision = decideMessage({ ...base, sentThisMonth: 500 });
    expect(decision).toMatchObject({ kind: "skip", status: "skipped_quota" });
    expect(decision.kind === "skip" && decision.reason).toBe(
      "Limite de 500 envios do mês atingido. Os envios voltam no dia 1º.",
    );
    expect(decideMessage({ ...base, sentThisMonth: 499 })).toEqual({ kind: "send" });
  });

  it("RN-14: WhatsApp fora do ar segura a mensagem", () => {
    for (const status of ["pending_qr", "disconnected", "error", "banned", null] as const) {
      expect(decideMessage({ ...base, connectionStatus: status })).toMatchObject({ kind: "hold", status: "waiting_connection" });
    }
  });

  it("sem link do Google ou sem template falha com motivo", () => {
    expect(decideMessage({ ...base, hasReviewUrl: false })).toMatchObject({ kind: "fail" });
    expect(decideMessage({ ...base, hasTemplate: false })).toMatchObject({ kind: "fail" });
  });

  it("RN-08: fora da janela reagenda para a próxima abertura", () => {
    const night = { ...base, now: new Date("2026-12-05T00:30:00Z"), dueAt: new Date("2026-12-05T00:30:00Z") }; // sex 21h30
    const decision = decideMessage(night);
    expect(decision).toMatchObject({ kind: "reschedule" });
    expect(decision.kind === "reschedule" && decision.at.toISOString()).toBe("2026-12-05T12:00:00.000Z");
  });

  it("RN-11: 150 por dia reagenda para amanhã 9h", () => {
    const decision = decideMessage({ ...base, sentToday: 150 });
    expect(decision.kind === "reschedule" && decision.at.toISOString()).toBe("2026-12-05T12:00:00.000Z");
  });
});

describe("créditos e trial (RN-19)", () => {
  it("trial vencido segura em paused_billing, antes dos créditos", () => {
    expect(decideMessage({ ...base, trialEndsAt: base.now, availableCredits: 0 })).toMatchObject({ kind: "hold", status: "paused_billing" });
    expect(decideMessage({ ...base, trialEndsAt: null })).toMatchObject({ kind: "hold", status: "paused_billing" });
  });

  it("assinatura ativa não depende de trialEndsAt", () => {
    expect(decideMessage({ ...base, subscriptionStatus: "active", trialEndsAt: new Date("2026-01-01T00:00:00Z") })).toEqual({ kind: "send" });
  });

  it("sem créditos segura em paused_quota (não descarta)", () => {
    expect(decideMessage({ ...base, availableCredits: 0 })).toMatchObject({ kind: "hold", status: "paused_quota" });
  });

  it("proteções anteriores vêm antes dos créditos (consentimento, opt-out, 30 dias)", () => {
    expect(decideMessage({ ...base, availableCredits: 0, hasConsent: false })).toMatchObject({ status: "skipped_no_consent" });
    expect(decideMessage({ ...base, availableCredits: 0, optedOut: true })).toMatchObject({ status: "skipped_opt_out" });
    expect(decideMessage({ ...base, availableCredits: 0, sentRecentlyToSamePhone: true })).toMatchObject({ status: "skipped_duplicate" });
  });
});

describe("pacotes pós-fim da assinatura (C4d, RN-19 × RN-16)", () => {
  it("expired com pacote válido e saldo envia (pacote tem validade própria)", () => {
    expect(decideMessage({ ...base, subscriptionStatus: "expired", availableCredits: 3, packCredits: 3 })).toEqual({ kind: "send" });
  });

  it("canceled com pacote válido e saldo envia", () => {
    expect(decideMessage({ ...base, subscriptionStatus: "canceled", availableCredits: 2, packCredits: 2 })).toEqual({ kind: "send" });
  });

  it("expired/canceled sem pacote continua paused_billing", () => {
    expect(decideMessage({ ...base, subscriptionStatus: "expired", availableCredits: 0, packCredits: 0 })).toMatchObject({
      kind: "hold",
      status: "paused_billing",
    });
    expect(decideMessage({ ...base, subscriptionStatus: "canceled", availableCredits: 0, packCredits: 0 })).toMatchObject({
      status: "paused_billing",
    });
  });

  it("saldo agregado sem origem de pacote não destrava (sinal é por origem)", () => {
    expect(decideMessage({ ...base, subscriptionStatus: "expired", availableCredits: 5, packCredits: 0 })).toMatchObject({
      status: "paused_billing",
    });
  });

  it("pacote não destrava status ausente nem ignora as proteções anteriores", () => {
    expect(decideMessage({ ...base, subscriptionStatus: null, availableCredits: 3, packCredits: 3 })).toMatchObject({
      status: "paused_billing",
    });
    expect(decideMessage({ ...base, subscriptionStatus: "expired", packCredits: 3, availableCredits: 3, hasConsent: false })).toMatchObject({
      status: "skipped_no_consent",
    });
    expect(decideMessage({ ...base, subscriptionStatus: "expired", packCredits: 3, availableCredits: 3, optedOut: true })).toMatchObject({
      status: "skipped_opt_out",
    });
  });

  it("com pacote, expired ainda respeita créditos totais, limite mensal e conexão", () => {
    const withPack = { ...base, subscriptionStatus: "expired" as const, packCredits: 3 };
    expect(decideMessage({ ...withPack, availableCredits: 0 })).toMatchObject({ status: "paused_quota" });
    expect(decideMessage({ ...withPack, availableCredits: 3, sentThisMonth: 500 })).toMatchObject({ status: "skipped_quota" });
    expect(decideMessage({ ...withPack, availableCredits: 3, connectionStatus: "disconnected" })).toMatchObject({
      status: "waiting_connection",
    });
  });

  it("não muda trialing/active/past_due: pacote é irrelevante nesses status", () => {
    expect(decideMessage({ ...base, packCredits: 3 })).toEqual({ kind: "send" });
    expect(decideMessage({ ...base, subscriptionStatus: "active", packCredits: 0, availableCredits: 0 })).toMatchObject({
      status: "paused_quota",
    });
    expect(decideMessage({ ...base, subscriptionStatus: "past_due", packCredits: 3, availableCredits: 3 })).toEqual({ kind: "send" });
    expect(decideMessage({ ...base, trialEndsAt: base.now, packCredits: 3, availableCredits: 3 })).toMatchObject({
      status: "paused_billing",
    });
  });
});

describe("afterSendFailure (RN-13)", () => {
  const now = new Date("2026-12-04T15:00:00Z");
  const transient = { kind: "transient" as const, message: "timeout" };

  it("tenta de novo em 5 min, 30 min e 2 h; depois falha", () => {
    expect(afterSendFailure(now, 0, transient)).toMatchObject({ kind: "retry", attempts: 1, at: new Date("2026-12-04T15:05:00Z") });
    expect(afterSendFailure(now, 1, transient)).toMatchObject({ kind: "retry", attempts: 2, at: new Date("2026-12-04T15:30:00Z") });
    expect(afterSendFailure(now, 2, transient)).toMatchObject({ kind: "retry", attempts: 3, at: new Date("2026-12-04T17:00:00Z") });
    expect(afterSendFailure(now, 3, transient)).toMatchObject({ kind: "fail", attempts: 4 });
  });

  it("resultado incerto vira 'uncertain': sem nova tentativa", () => {
    expect(afterSendFailure(now, 0, { ...transient, uncertain: true })).toMatchObject({ kind: "uncertain", attempts: 1, reason: expect.stringMatching(/incerto/) });
  });

  it("falha confirmada continua no fluxo normal de nova tentativa", () => {
    expect(afterSendFailure(now, 0, { ...transient, uncertain: false })).toMatchObject({ kind: "retry", attempts: 1 });
  });

  it("número inválido falha direto", () => {
    expect(afterSendFailure(now, 0, { kind: "invalid_phone", message: "x" })).toMatchObject({ kind: "fail" });
  });

  it("token inválido ou desconectado segura a mensagem sem gastar tentativa", () => {
    expect(afterSendFailure(now, 1, { kind: "auth", message: "x" })).toMatchObject({ kind: "hold", attempts: 1 });
    expect(afterSendFailure(now, 1, { kind: "not_connected", message: "x" })).toMatchObject({ kind: "hold" });
  });
});
