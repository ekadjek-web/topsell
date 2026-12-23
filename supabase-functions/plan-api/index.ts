// TOPSELL · «План продаж»: вход для сайта по коду-приглашению. Права (кабинеты, раздел «Продажи», право менять, утверждение) проверяет база в plan_remote.
import postgres from "npm:postgres@3.4.5";
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 3 });
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, "content-type": "application/json" } });
// себестоимость и прибыль видят те, кому открыты «Финансы» или «Товары», — как и на остальном сайте
const HIDE = new Set(["cogs", "cogs_src", "gross", "margin", "net", "net_pct", "profitability", "tax"]);
function strip(o: any): any {
  if (Array.isArray(o)) return o.filter((x) => !(x && x.key === "cogs")).map(strip);
  if (o && typeof o === "object") { const r: any = {}; for (const k in o) if (!HIDE.has(k)) r[k] = strip(o[k]); return r; }
  return o;
}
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
    const [{ r }] = await sql`select plan_remote(${code}, ${String(body.action ?? "").slice(0, 30)}, ${sql.json(body.args ?? {})}::jsonb) as r`;
    const s = m.perms?.s, open = m.role === "owner" || !Array.isArray(s) || s.includes("finance") || s.includes("goods");
    return json({ data: open ? r : { ...strip(r), nofin: true } });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e).slice(0, 300) }, 403);
  }
});
