// TOPSELL · ответы на обращения (колокольчик): вход для сайта по коду-приглашению. Права (кабинет, раздел «Документы») проверяет база в appeal_remote.
import postgres from "npm:postgres@3.4.5";
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 3 });
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, "content-type": "application/json" } });
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  let body: any;
  try { body = await req.json(); } catch { return json({ error: "bad json" }, 400); }
  const code = String(body?.code ?? "").trim();
  if (code.length < 12 || code.length > 64) return json({ error: "Неверный код доступа" }, 401);
  try {
    const [{ m }] = await sql`select team_auth(${code}) as m`;
    if (!m) return json({ error: "Код не найден или доступ отключён" }, 401);
    const a = body.args ?? {}, args: Record<string, string> = {};
    for (const k of ["cab", "op", "kind", "ref", "title", "ticket", "filed_at"]) if (a[k] != null) args[k] = String(a[k]).slice(0, 300);
    const [{ r }] = await sql`select appeal_remote(${code}, ${String(body.action ?? "").slice(0, 30)}, ${sql.json(args)}::jsonb) as r`;
    return json({ data: r });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e).slice(0, 300) }, 403);
  }
});
