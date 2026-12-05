import { describe, expect, it } from "vitest";
import {
  businessStepSchema,
  googleStepSchema,
  normalizePhoneBR,
  parseGoogleReviewLink,
  signUpSchema,
  templateStepSchema,
  whatsappStepSchema,
} from "@/lib/validation";

describe("normalizePhoneBR (telefones em E.164)", () => {
  it.each([
    ["(21) 99999-1234", "+5521999991234"],
    ["21 99999 1234", "+5521999991234"],
    ["+55 21 99999-1234", "+5521999991234"],
    ["(11) 3456-7890", "+551134567890"],
  ])("%s → %s", (input, expected) => {
    expect(normalizePhoneBR(input)).toBe(expected);
  });

  it.each(["123", "abc", "(00) 99999-1234", ""])("recusa %j", (input) => {
    expect(normalizePhoneBR(input)).toBeNull();
  });
});

describe("parseGoogleReviewLink (passo 2, RN-02)", () => {
  it("monta o link direto de avaliação quando há placeid", () => {
    expect(parseGoogleReviewLink("https://search.google.com/local/writereview?placeid=ChIJN1t_tDeuEmsRUsoyG83frY4")).toEqual({
      reviewUrl: "https://search.google.com/local/writereview?placeid=ChIJN1t_tDeuEmsRUsoyG83frY4",
      placeId: "ChIJN1t_tDeuEmsRUsoyG83frY4",
    });
  });

  it.each([
    "https://maps.app.goo.gl/AbCdEf123",
    "https://g.page/r/CQx1abc/review",
    "https://www.google.com/maps/place/Sal%C3%A3o+da+Ana",
    "https://www.google.com.br/maps/place/Barbearia",
  ])("aceita link do Google sem place_id e guarda como veio: %s", (url) => {
    const parsed = parseGoogleReviewLink(url);
    expect(parsed?.placeId).toBeNull();
    expect(parsed?.reviewUrl).toBe(new URL(url).toString());
  });

  it.each([
    "http://maps.app.goo.gl/AbCdEf123",
    "https://google.com.evil.com/maps",
    "https://evilgoogle.com/maps",
    "https://instagram.com/salao",
    "javascript:alert(1)",
    "maps.app.goo.gl/AbCdEf123",
    "",
  ])("recusa %j", (url) => {
    expect(parseGoogleReviewLink(url)).toBeNull();
  });

  it("schema devolve mensagem em português", () => {
    const result = googleStepSchema.safeParse({ googleUrl: "https://instagram.com/x" });
    expect(result.success).toBe(false);
    expect(result.error?.issues[0]?.message).toMatch(/Link inválido/);
  });
});

describe("businessStepSchema (passo 1)", () => {
  it("normaliza o telefone e aceita os 3 tipos", () => {
    const result = businessStepSchema.parse({ name: " Salão da Ana ", segment: "salao", phone: "(21) 98888-7777" });
    expect(result).toEqual({ name: "Salão da Ana", segment: "salao", phone: "+5521988887777" });
  });

  it("recusa tipo fora da lista e campos vazios", () => {
    const result = businessStepSchema.safeParse({ name: "", segment: "academia", phone: "" });
    expect(result.success).toBe(false);
    const fields = result.error?.issues.map((i) => i.path[0]);
    expect(fields).toEqual(expect.arrayContaining(["name", "segment", "phone"]));
  });
});

describe("templateStepSchema (passo 3)", () => {
  it("exige {link_avaliacao}", () => {
    expect(templateStepSchema.safeParse({ body: "Oi {nome_cliente}, obrigado pela visita!" }).success).toBe(false);
    expect(templateStepSchema.safeParse({ body: "Oi {nome_cliente}, avalie aqui: {link_avaliacao}" }).success).toBe(true);
  });

  it("limita a 600 caracteres", () => {
    const body = `${"a".repeat(590)} {link_avaliacao}`;
    expect(templateStepSchema.safeParse({ body }).success).toBe(false);
  });
});

describe("whatsappStepSchema (passo 4)", () => {
  it("aceita credenciais no formato da Z-API", () => {
    expect(
      whatsappStepSchema.safeParse({ instanceId: "3C0FFEE1234567890ABCDEF123456789", token: "F1a2b3c4d5e6f7a8b9c0d1e2" }).success,
    ).toBe(true);
  });

  it("recusa espaços e caracteres especiais", () => {
    expect(whatsappStepSchema.safeParse({ instanceId: "abc def ghi", token: "x" }).success).toBe(false);
  });
});

describe("signUpSchema (cadastro)", () => {
  const valid = {
    fullName: "Ana Souza",
    email: "ANA@Exemplo.com ",
    password: "senha-segura-1",
    whatsapp: "(21) 99999-1234",
    terms: "on",
  };

  it("normaliza e-mail e WhatsApp", () => {
    const result = signUpSchema.parse(valid);
    expect(result.email).toBe("ana@exemplo.com");
    expect(result.whatsapp).toBe("+5521999991234");
  });

  it("exige aceite dos termos", () => {
    const { terms: _terms, ...withoutTerms } = valid;
    const result = signUpSchema.safeParse(withoutTerms);
    expect(result.success).toBe(false);
    expect(result.error?.issues[0]?.path[0]).toBe("terms");
  });

  it("exige senha com 8 caracteres", () => {
    expect(signUpSchema.safeParse({ ...valid, password: "1234567" }).success).toBe(false);
  });
});
