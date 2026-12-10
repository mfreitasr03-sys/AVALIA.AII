// Tradutor mínimo REST → SQL para testes de integração SEM Docker.
//
// Cobre só o subconjunto da API do PostgREST que o servidor do Avalia.AI usa com o service role:
// select de colunas simples, filtros eq/neq/in/is/gt/gte/lt/lte, order, limit, single,
// count=exact (HEAD), insert/update/delete com return=representation e /rpc.
// NÃO cobre: recursos embutidos (select com "tabela(...)"), RLS via JWT do usuário, Auth.
// Qualquer coisa fora disso lança erro para não mascarar diferenças com o PostgREST real.

import type { Pool, PoolClient } from "pg";

type Json = Record<string, unknown>;

const IDENT = /^[a-z_][a-z0-9_]*$/;

function ident(name: string): string {
  if (!IDENT.test(name)) throw new Error(`fake-postgrest: identificador não suportado: ${name}`);
  return `"${name}"`;
}

function parseSelect(select: string | null): string[] | null {
  if (!select || select === "*") return null;
  if (select.includes("(")) throw new Error(`fake-postgrest: select com recurso embutido não suportado: ${select}`);
  return select.split(",").map((c) => c.trim()).filter(Boolean);
}

function parseInList(value: string): string[] {
  const inner = value.replace(/^\(/, "").replace(/\)$/, "");
  if (inner === "") return [];
  return inner.split(",").map((v) => v.replace(/^"|"$/g, ""));
}

function buildWhere(params: URLSearchParams, values: unknown[]): string {
  const clauses: string[] = [];
  params.forEach((raw, key) => {
    if (["select", "order", "limit", "offset", "columns", "on_conflict"].includes(key)) return;
    const col = ident(key);
    const dot = raw.indexOf(".");
    const op = raw.slice(0, dot);
    const value = raw.slice(dot + 1);
    const push = (v: unknown) => {
      values.push(v);
      return `$${values.length}`;
    };
    // Negação do PostgREST (ex.: .not("col", "is", null) → col=not.is.null), usada por
    // resume-pack-purchases.ts e resumePendingCancelEffectuations (C4b-3/E8).
    if (op === "not" && value === "is.null") {
      clauses.push(`${col} is not null`);
      return;
    }
    switch (op) {
      case "eq":
        clauses.push(`${col}::text = ${push(value)}`);
        break;
      case "neq":
        clauses.push(`${col}::text <> ${push(value)}`);
        break;
      case "in":
        clauses.push(`${col}::text = any(${push(parseInList(value))}::text[])`);
        break;
      case "is":
        if (value !== "null") throw new Error(`fake-postgrest: is.${value} não suportado`);
        clauses.push(`${col} is null`);
        break;
      case "gt":
      case "gte":
      case "lt":
      case "lte": {
        const sym = { gt: ">", gte: ">=", lt: "<", lte: "<=" }[op];
        clauses.push(`${col} ${sym} ${push(value)}`);
        break;
      }
      default:
        throw new Error(`fake-postgrest: operador não suportado: ${op}`);
    }
  });
  return clauses.length ? `where ${clauses.join(" and ")}` : "";
}

function project(rows: Json[], columns: string[] | null): Json[] {
  if (!columns) return rows;
  return rows.map((row) => Object.fromEntries(columns.map((c) => [c, row[c]])));
}

function errorResponse(status: number, error: { code?: string; message: string; details?: string | null; hint?: string | null }) {
  return new Response(JSON.stringify({ code: error.code ?? "", message: error.message, details: error.details ?? null, hint: error.hint ?? null }), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function pgErrorStatus(code: string | undefined): number {
  if (code === "23505") return 409;
  if (code === "42501") return 403;
  return 400;
}

export function createFakePostgrest(pool: Pool, options: { role: string }) {
  async function withRole<T>(fn: (client: PoolClient) => Promise<T>): Promise<T> {
    const client = await pool.connect();
    try {
      await client.query("begin");
      await client.query(`set local role ${ident(options.role)}`);
      const result = await fn(client);
      await client.query("commit");
      return result;
    } catch (error) {
      await client.query("rollback");
      throw error;
    } finally {
      client.release();
    }
  }

  async function handleRpc(fn: string, body: Json): Promise<Response> {
    const names = Object.keys(body);
    const values = names.map((n) => body[n]);
    const args = names.map((n, i) => `${ident(n)} => $${i + 1}`).join(", ");
    return withRole(async (client) => {
      const meta = await client.query<{ proretset: boolean; scalar: boolean }>(
        `select p.proretset, t.typtype <> 'c' and t.typname not in ('record') as scalar
           from pg_proc p join pg_type t on t.oid = p.prorettype
          where p.proname = $1 and p.pronamespace = 'public'::regnamespace limit 1`,
        [fn],
      );
      const info = meta.rows[0];
      if (!info) return errorResponse(404, { code: "PGRST202", message: `função ${fn} não encontrada` });
      if (info.proretset || !info.scalar) {
        const res = await client.query<{ row: Json }>(`select to_jsonb(r) as row from public.${ident(fn)}(${args}) r`, values);
        return Response.json(res.rows.map((r) => r.row));
      }
      const res = await client.query<{ v: unknown }>(`select public.${ident(fn)}(${args}) as v`, values);
      return Response.json(res.rows[0]?.v ?? null);
    });
  }

  async function handleTable(method: string, table: string, params: URLSearchParams, headers: Headers, body: unknown) {
    const t = `public.${ident(table)}`;
    const columns = parseSelect(params.get("select"));
    const prefer = headers.get("Prefer") ?? "";
    const wantsCount = /count=exact/.test(prefer);
    const wantsObject = (headers.get("Accept") ?? "").includes("vnd.pgrst.object");
    const values: unknown[] = [];

    return withRole(async (client) => {
      let rows: Json[] = [];
      if (method === "GET" || method === "HEAD") {
        const where = buildWhere(params, values);
        const order = params.get("order");
        const orderSql = order
          ? `order by ${order
              .split(",")
              .map((part) => {
                const [col = "", dir = "asc"] = part.split(".");
                return `${ident(col)} ${dir === "desc" ? "desc" : "asc"}`;
              })
              .join(", ")}`
          : "";
        const limit = params.get("limit");
        const limitSql = limit ? `limit ${Number(limit)}` : "";
        if (method === "HEAD" || wantsCount) {
          const countRes = await client.query<{ n: string }>(`select count(*)::text as n from ${t} ${where}`, values);
          const total = Number(countRes.rows[0]?.n ?? 0);
          if (method === "HEAD") {
            return new Response(null, { status: 200, headers: { "Content-Range": `*/${total}` } });
          }
        }
        const res = await client.query<{ row: Json }>(`select to_jsonb(x) as row from ${t} x ${where} ${orderSql} ${limitSql}`, values);
        rows = res.rows.map((r) => r.row);
      } else if (method === "POST") {
        const list = (Array.isArray(body) ? body : [body]) as Json[];
        const cols = [...new Set(list.flatMap((r) => Object.keys(r)))];
        values.push(JSON.stringify(list));
        const colSql = cols.map(ident).join(", ");
        const res = await client.query<{ row: Json }>(
          `insert into ${t} (${colSql}) select ${colSql} from jsonb_populate_recordset(null::${t}, $1::jsonb) returning to_jsonb(${t}.*) as row`,
          values,
        );
        rows = res.rows.map((r) => r.row);
      } else if (method === "PATCH") {
        const patch = body as Json;
        values.push(JSON.stringify(patch));
        const sets = Object.keys(patch)
          .map((c) => `${ident(c)} = (jsonb_populate_record(null::${t}, $1::jsonb)).${ident(c)}`)
          .join(", ");
        const where = buildWhere(params, values);
        const res = await client.query<{ row: Json }>(`update ${t} set ${sets} ${where} returning to_jsonb(${t}.*) as row`, values);
        rows = res.rows.map((r) => r.row);
      } else if (method === "DELETE") {
        const where = buildWhere(params, values);
        if (!where) throw new Error("fake-postgrest: DELETE sem filtro");
        const res = await client.query<{ row: Json }>(`delete from ${t} ${where} returning to_jsonb(${t}.*) as row`, values);
        rows = res.rows.map((r) => r.row);
      } else {
        throw new Error(`fake-postgrest: método ${method} não suportado`);
      }

      const out = project(rows, columns);
      const returnsBody = method === "GET" || /return=representation/.test(prefer);
      if (!returnsBody) return new Response(null, { status: method === "POST" ? 201 : 204 });
      if (wantsObject) {
        if (out.length !== 1) {
          return errorResponse(406, {
            code: "PGRST116",
            message: "JSON object requested, multiple (or no) rows returned",
            details: `The result contains ${out.length} rows`,
          });
        }
        return Response.json(out[0]);
      }
      const headersOut: Record<string, string> = {};
      if (wantsCount) headersOut["Content-Range"] = `0-${Math.max(out.length - 1, 0)}/${out.length}`;
      return Response.json(out, { headers: headersOut });
    });
  }

  /** Implementação de fetch para o supabase-js: createClient(url, key, { global: { fetch } }) ou globalThis.fetch. */
  return async function fakeFetch(input: string | URL | Request, init?: RequestInit): Promise<Response> {
    const request = input instanceof Request ? input : new Request(input, init);
    const url = new URL(request.url);
    const path = url.pathname.replace(/^\/rest\/v1\//, "");
    const text = request.method === "GET" || request.method === "HEAD" ? "" : await request.text();
    const body: unknown = text ? JSON.parse(text) : {};
    try {
      if (path.startsWith("rpc/")) return await handleRpc(path.slice(4), body as Json);
      return await handleTable(request.method, path, url.searchParams, request.headers, body);
    } catch (error) {
      const pgError = error as { code?: string; message: string; detail?: string; hint?: string };
      return errorResponse(pgErrorStatus(pgError.code), {
        code: pgError.code,
        message: pgError.message,
        details: pgError.detail ?? null,
        hint: pgError.hint ?? null,
      });
    }
  };
}
