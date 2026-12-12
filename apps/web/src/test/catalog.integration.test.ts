// Paridade entre o catálogo do banco (plan_credits / plan_offer) e o de @avalia/shared.
// Qualquer divergência falha aqui: os valores não podem mudar só de um lado.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { Pool } from "pg";
import { LEGACY_PLANS, PLANS, TRIAL } from "@avalia/shared";

const DATABASE_URL = process.env.DATABASE_URL;
const describeIfDb = DATABASE_URL ? describe : describe.skip;

describeIfDb("catálogo: banco x @avalia/shared", () => {
  let pool: Pool;
  beforeAll(() => {
    pool = new Pool({ connectionString: DATABASE_URL });
  });
  afterAll(async () => {
    await pool?.end();
  });

  it("cada plano vendável tem a mesma cota, preço e pacote nos dois lados", async () => {
    for (const [plan, offer] of Object.entries(PLANS)) {
      const { rows } = await pool.query("select credits, price_cents, pack_credits, pack_price_cents from plan_offer($1::plan_t)", [plan]);
      expect(rows, plan).toEqual([
        { credits: offer.creditsPerCycle, price_cents: offer.priceCents, pack_credits: offer.pack.credits, pack_price_cents: offer.pack.priceCents },
      ]);
    }
  });

  it("trial e planos antigos", async () => {
    const trial = await pool.query("select plan_credits('trial') as n");
    expect(trial.rows[0].n).toBe(TRIAL.credits);
    for (const plan of Object.keys(LEGACY_PLANS)) {
      expect((await pool.query("select plan_credits($1) as n", [plan])).rows[0].n, plan).toBeNull();
      expect((await pool.query("select count(*)::int as n from plan_offer($1::plan_t)", [plan])).rows[0].n, plan).toBe(0);
    }
  });

  it("o banco não oferece plano vendável fora do catálogo", async () => {
    // OFFSET 0 é cerca de otimização: sem ela, conforme o plano escolhido
    // (estatísticas/autovacuum), o cast ::plan_t pode ser avaliado sobre
    // enumlabels de OUTROS enums (ex.: 'salao' de segment_t) antes do filtro
    // typname = 'plan_t', e a consulta falha de forma intermitente.
    const { rows } = await pool.query(
      `select plan from (
         select e.enumlabel as plan
           from pg_enum e join pg_type t on t.oid = e.enumtypid
          where t.typname = 'plan_t'
          offset 0
       ) labels
       where exists (select 1 from plan_offer(labels.plan::plan_t))`,
    );
    expect(rows.map((r: { plan: string }) => r.plan).sort()).toEqual(Object.keys(PLANS).sort());
  });
});
