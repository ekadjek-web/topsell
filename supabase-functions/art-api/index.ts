// TOPSELL · «Артикулы за период»: вход для сайта по коду-приглашению. Нужны свой кабинет и раздел «Финансы».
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
    const secs = m.role === "owner" || !Array.isArray(m.perms?.s) ? null : m.perms.s;   // старые приглашения без perms — все разделы
    if (secs && !secs.includes("finance")) throw new Error("Этот раздел вам не открыт");
    const a = body.args ?? {}, cab = String(a.cab ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(cab) || !(m.cabinets ?? []).includes(cab)) throw new Error("Нет доступа к этому кабинету");
    if (body.action !== "art_period") return json({ error: "unknown action" }, 400);
    const wks = (Array.isArray(a.wks) ? a.wks : []).map(String).filter((x: string) => /^\d{4}-\d{2}-\d{2}$/.test(x)).slice(0, 120);
    if (!wks.length) throw new Error("Не выбран период");
    const [{ r }] = await sql`select app_article_period(${cab}::uuid, string_to_array(${wks.join(",")}, ',')::date[]) as r`;
    return json({ data: r });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e).slice(0, 300) }, 403);
  }
});
