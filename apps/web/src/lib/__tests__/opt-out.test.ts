import { describe, expect, it } from "vitest";
import { isOptedOut, optOutPhoneForms } from "@/lib/sending/opt-out";
import type { AdminClient } from "@/lib/supabase/admin";

// ALTO-1 da auditoria da E12v.2: a checagem de SAIR do worker buscava todos
// os opt-outs do negócio sem limite; o teto de linhas do PostgREST (1000)
// podia esconder o SAIR e a mensagem saía. A consulta tem que ser dirigida
// às formas possíveis do telefone, e erro de leitura nunca vira "sem opt-out".

type Row = { business_id: string; phone_e164: string };

/** Admin falso que aplica eq/in/limit sobre as linhas, como o PostgREST. */
function fakeAdmin(rows: Row[], error: { message: string } | null = null) {
  const calls: { table?: string; eq: [string, string][]; in: [string, string[]][]; limit?: number } = {
    eq: [],
    in: [],
  };
  const builder = {
    select: () => builder,
    eq: (column: string, value: string) => {
      calls.eq.push([column, value]);
      return builder;
    },
    in: (column: string, values: string[]) => {
      calls.in.push([column, values]);
      return builder;
    },
    limit: (n: number) => {
      calls.limit = n;
      return builder;
    },
    then: (resolve: (r: { data: Row[] | null; error: { message: string } | null }) => void) => {
      if (error) return resolve({ data: null, error });
      let out = rows;
      for (const [column, value] of calls.eq) out = out.filter((r) => r[column as keyof Row] === value);
      for (const [column, values] of calls.in) out = out.filter((r) => values.includes(r[column as keyof Row]));
      if (calls.limit !== undefined) out = out.slice(0, calls.limit);
      return resolve({ data: out, error: null });
    },
  };
  const admin = {
    from: (table: string) => {
      calls.table = table;
      return builder;
    },
  } as unknown as AdminClient;
  return { admin, calls };
}

const BIZ = "biz-1";
const COM_9 = "+5521988881234";
const SEM_9 = "+552188881234";

describe("isOptedOut (checagem de SAIR do worker)", () => {
  it("SAIR gravado sem o 9 barra envio para o cadastro com o 9", async () => {
    const { admin } = fakeAdmin([{ business_id: BIZ, phone_e164: SEM_9 }]);
    await expect(isOptedOut(admin, BIZ, COM_9)).resolves.toBe(true);
  });

  it("SAIR gravado com o 9 barra envio para o cadastro sem o 9", async () => {
    const { admin } = fakeAdmin([{ business_id: BIZ, phone_e164: COM_9 }]);
    await expect(isOptedOut(admin, BIZ, SEM_9)).resolves.toBe(true);
  });

  it("sem SAIR do telefone, libera; SAIR de outro negócio não barra", async () => {
    const { admin } = fakeAdmin([
      { business_id: "outro-negocio", phone_e164: COM_9 },
      { business_id: BIZ, phone_e164: "+5521999990000" },
    ]);
    await expect(isOptedOut(admin, BIZ, COM_9)).resolves.toBe(false);
  });

  it("consulta dirigida: .in só com as formas do telefone, com limit", async () => {
    const { admin, calls } = fakeAdmin([]);
    await isOptedOut(admin, BIZ, COM_9);
    expect(calls.table).toBe("opt_outs");
    expect(calls.eq).toEqual([["business_id", BIZ]]);
    expect(calls.in).toHaveLength(1);
    expect(calls.in[0]![0]).toBe("phone_e164");
    expect(new Set(calls.in[0]![1])).toEqual(new Set([COM_9, SEM_9]));
    expect(calls.limit).toBe(1);
  });

  it("erro de leitura lança em vez de liberar o envio", async () => {
    const { admin } = fakeAdmin([], { message: "conexão perdida" });
    await expect(isOptedOut(admin, BIZ, COM_9)).rejects.toThrow(/opt_outs\.select/);
  });

  it("telefone implausível não casa com opt-out implausível diferente", async () => {
    const { admin } = fakeAdmin([{ business_id: BIZ, phone_e164: "+5500000000000" }]);
    await expect(isOptedOut(admin, BIZ, "+5511111111111")).resolves.toBe(false);
  });
});

describe("optOutPhoneForms", () => {
  it("celular brasileiro: canônica + variante sem o 9", () => {
    expect(new Set(optOutPhoneForms(SEM_9))).toEqual(new Set([COM_9, SEM_9]));
    expect(new Set(optOutPhoneForms(COM_9))).toEqual(new Set([COM_9, SEM_9]));
  });

  it("fixo e estrangeiro não ganham variante com 9", () => {
    expect(optOutPhoneForms("+552134567890")).toEqual(["+552134567890"]);
    expect(optOutPhoneForms("+14155551234")).toEqual(["+14155551234"]);
  });
});
