import { describe, expect, it } from "vitest";
import {
  canSaveStep,
  homePathFor,
  maxReachableStep,
  progressAfterSaving,
  renderTemplatePreview,
  resolveStep,
} from "@/lib/onboarding";
import { isAuthPage, isProtectedPath, safeNextPath } from "@/lib/routes";

describe("ordem dos passos (não permite pular obrigatórios)", () => {
  it("negócio novo só alcança o passo 1", () => {
    expect(maxReachableStep(0)).toBe(1);
    expect(resolveStep("3", 0)).toBe(1);
    expect(resolveStep(undefined, 0)).toBe(1);
  });

  it("depois do passo 2, abre o 3 por padrão e permite voltar ao 1", () => {
    expect(resolveStep(undefined, 2)).toBe(3);
    expect(resolveStep("1", 2)).toBe(1);
    expect(resolveStep("4", 2)).toBe(3);
  });

  it("ignora ?passo inválido", () => {
    expect(resolveStep("abc", 1)).toBe(2);
    expect(resolveStep("-1", 1)).toBe(2);
    expect(resolveStep("2.5", 1)).toBe(2);
  });

  it("nunca passa do passo 4", () => {
    expect(maxReachableStep(4)).toBe(4);
    expect(resolveStep("9", 4)).toBe(4);
  });

  it("só salva um passo com os anteriores concluídos", () => {
    expect(canSaveStep(1, 0)).toBe(true);
    expect(canSaveStep(2, 0)).toBe(false);
    expect(canSaveStep(3, 1)).toBe(false);
    expect(canSaveStep(4, 3)).toBe(true);
  });

  it("refazer um passo anterior não regride o progresso", () => {
    expect(progressAfterSaving(1, 3)).toBe(3);
    expect(progressAfterSaving(2, 1)).toBe(2);
  });
});

describe("destino após login", () => {
  it("onboarding pendente vai para /onboarding, mesmo com ?next", () => {
    expect(homePathFor({ onboarding_completed_at: null }, "/dashboard")).toBe("/onboarding");
  });

  it("onboarding completo vai para /dashboard ou para o ?next", () => {
    expect(homePathFor({ onboarding_completed_at: "2026-12-05T10:00:00Z" })).toBe("/dashboard");
    expect(homePathFor({ onboarding_completed_at: "2026-12-05T10:00:00Z" }, "/dashboard?x=1")).toBe("/dashboard?x=1");
  });
});

describe("rotas", () => {
  it("protege /dashboard e /onboarding (e subrotas)", () => {
    expect(isProtectedPath("/dashboard")).toBe(true);
    expect(isProtectedPath("/onboarding")).toBe(true);
    expect(isProtectedPath("/dashboard/x")).toBe(true);
    expect(isProtectedPath("/dashboards")).toBe(false);
    expect(isProtectedPath("/login")).toBe(false);
  });

  it("identifica páginas de login e cadastro", () => {
    expect(isAuthPage("/login")).toBe(true);
    expect(isAuthPage("/cadastro")).toBe(true);
    expect(isAuthPage("/")).toBe(false);
  });

  it("safeNextPath bloqueia redirecionamento para fora do app", () => {
    expect(safeNextPath("/onboarding")).toBe("/onboarding");
    expect(safeNextPath("https://evil.com")).toBe("/dashboard");
    expect(safeNextPath("//evil.com")).toBe("/dashboard");
    expect(safeNextPath("/\\evil.com")).toBe("/dashboard");
    expect(safeNextPath(null, "/onboarding")).toBe("/onboarding");
  });
});

describe("prévia do template", () => {
  it("substitui as três variáveis", () => {
    expect(renderTemplatePreview("Oi {nome_cliente}! {nome_negocio}: {link_avaliacao}", "Salão da Ana")).toBe(
      "Oi Ana! Salão da Ana: https://anota.ai/r/k7Qm2xPa",
    );
  });
});
