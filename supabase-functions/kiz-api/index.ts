// TOPSELL · раздел «КИЗ»: вход для сайта по коду-приглашению. Права (кабинет, раздел «Поставки», изменения) проверяет база в kiz_remote.
import postgres from "npm:postgres@3.4.5";
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 3 });
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, "content-type": "application/json" } });
const str = (v: unknown, n: number) => String(v ?? "").slice(0, n);
const int = (v: unknown) => Math.min(100000, Math.max(0, Math.floor(Number(v) || 0)));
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
    const a = body.args ?? {}, op = str(a.op, 10), args: any = { cab: str(a.cab, 36), op };
    const items = (Array.isArray(a.items) ? a.items : []).slice(0, 3000).filter((x: any) => Array.isArray(x) && /^\d{1,15}$/.test(String(x[0])));
    if (op === "gtin") args.items = items.map((x: any) => [String(x[0]), str(x[1], 60), str(x[2], 14)]);
    if (op === "create") { args.items = items.map((x: any) => [String(x[0]), str(x[1], 60), int(x[2]), int(x[3])]); args.shop = (Array.isArray(a.shop) ? a.shop : []).slice(0, 200).map((x: any) => str(x, 36)); if (Number(a.price) > 0) args.price = String(Number(a.price)); }
    if (op === "free") Object.assign(args, { nm: str(a.nm, 15), ts: str(a.ts, 60), qty: int(a.qty) });
    if (op === "status") Object.assign(args, { id: str(a.id, 36), to: str(a.to, 12) });
    if (op === "ref") Object.assign(args, { id: str(a.id, 36), ref: str(a.ref, 60) });
    const [{ r }] = await sql`select kiz_remote(${code}, ${str(body.action, 30)}, ${sql.json(args)}::jsonb) as r`;
    return json({ data: r });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e).slice(0, 300) }, 403);
  }
});
