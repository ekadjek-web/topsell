// TOPSELL · личная ссылка сотрудника на Telegram-бота. Вход по коду доступа с сайта, отвечает {linked, url}; кому бот не положен (руководитель, бухгалтер) — {}.
import postgres from "npm:postgres@3.4.5";
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 2 });
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, "content-type": "application/json" } });
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  let code = "";
  try { code = String((await req.json())?.code ?? "").trim(); } catch { return json({ error: "bad json" }, 400); }
  if (code.length < 12 || code.length > 64) return json({});
  try { const [{ r }] = await sql`select tg_link_info(${code}) as r`; return json(r ?? {}); }
  catch (_e) { return json({ error: "не получилось" }, 500); }
});
