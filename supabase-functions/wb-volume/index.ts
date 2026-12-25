// TOPSELL: объём товара в литрах, по которому WB считает логистику и хранение (колонка «Объем» в номенклатуре кабинета).
// Берём поле volume из отчёта о платном хранении за один день. За вызов — один кабинет: у кого данные самые старые.
// ?cab=<id>&day=ГГГГ-ММ-ДД — догрузить прошлый день (для товаров, которых уже нет на складе); свежие значения не затираются.
import postgres from "npm:postgres@3.4.5";
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 2 });
const BASE = "https://seller-analytics-api.wildberries.ru/api/v1/paid_storage";

async function load(cab: string | null, day: string | null) {
  const [c] = cab
    ? await sql`select id, name, coalesce(${day}::date, (now() at time zone 'Europe/Moscow')::date - 1)::text d from cabinets where id = ${cab}::uuid and is_active`
    : await sql`select c.id, c.name, ((now() at time zone 'Europe/Moscow')::date - 1)::text d from cabinets c
        where c.is_active and not exists (select 1 from wb_nm_facts f where f.cabinet_id = c.id and f.volume_day >= (now() at time zone 'Europe/Moscow')::date - 1)
        order by (select max(volume_day) from wb_nm_facts f where f.cabinet_id = c.id) nulls first, random() limit 1`;
  if (!c) return "всё загружено";
  const [{ token }] = await sql`select get_wb_token(${c.id}) as token`; if (!token) throw new Error(c.name + ": нет токена");
  const get = async (p: string) => { const r = await fetch(BASE + p, { headers: { Authorization: token }, signal: AbortSignal.timeout(60_000) }); if (!r.ok) throw new Error(`${c.name}: WB ${r.status}`); return r; };
  const task = (await (await get(`?dateFrom=${c.d}&dateTo=${c.d}`)).json())?.data?.taskId; if (!task) throw new Error(c.name + ": нет задания");
  let st = "";
  for (let i = 0; i < 9 && st !== "done"; i++) { await new Promise((ok) => setTimeout(ok, 6000)); st = (await (await get(`/tasks/${task}/status`)).json())?.data?.status; if (st === "canceled" || st === "purged") break; }
  if (st !== "done") throw new Error(`${c.name}: отчёт о хранении не готов (${st})`);
  const by = new Map<string, number>();
  for (const r of (await (await get(`/tasks/${task}/download`)).json()) ?? []) { const v = Number(r.volume); if (r.nmId && v > 0) by.set(String(r.nmId), Math.max(by.get(String(r.nmId)) ?? 0, v)); }
  const rows = [...by].map(([nm, v]) => ({ nm, v }));
  await sql`insert into wb_nm_facts (cabinet_id, nm_id, volume, volume_day) select ${c.id}::uuid, (e->>'nm')::bigint, (e->>'v')::numeric, ${c.d}::date from jsonb_array_elements(${JSON.stringify(rows)}::text::jsonb) e
    on conflict (cabinet_id, nm_id) do update set volume = excluded.volume, volume_day = excluded.volume_day where wb_nm_facts.volume_day is null or wb_nm_facts.volume_day <= excluded.volume_day`;
  return `${c.name}, ${c.d}: артикулов ${rows.length}`;
}

Deno.serve(async (req) => {
  const [{ ok }] = await sql`select check_cron_secret(${req.headers.get("x-cron-secret") ?? ""}) as ok`;
  if (!ok) return new Response("forbidden", { status: 403 });
  const u = new URL(req.url), cab = u.searchParams.get("cab"), day = u.searchParams.get("day");
  if (cab && !/^[0-9a-f-]{36}$/i.test(cab) || day && !/^\d{4}-\d\d-\d\d$/.test(day)) return Response.json({ error: "args" }, { status: 400 });
  try { return Response.json({ volume: await load(cab, day) }); }
  catch (e) { return Response.json({ error: String((e as Error).message ?? e).slice(0, 300) }, { status: 500 }); }
});
