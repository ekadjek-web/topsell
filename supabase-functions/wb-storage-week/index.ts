// TOPSELL: платное хранение по артикулам и размерам за неделю финотчёта (для «Хранение, %» в PDF-отчёте).
// За вызов — одна неделя одного кабинета из тех, что ещё не загружены. ?cab=<id>&wk=ГГГГ-ММ-ДД (понедельник) — загрузить конкретную.
import postgres from "npm:postgres@3.4.5";
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 2 });
const BASE = "https://seller-analytics-api.wildberries.ru/api/v1/paid_storage";

async function load(cab: string | null, wk: string | null) {
  const [c] = await sql`select c.id, c.name, f.wk::text d1, (f.wk + 6)::text d2 from fin_week f join cabinets c on c.id = f.cabinet_id
    where c.is_active and f.wk + 6 < (now() at time zone 'Europe/Moscow')::date
      and case when ${cab}::uuid is not null then c.id = ${cab}::uuid and f.wk = ${wk}::date
          else not exists (select 1 from wb_storage_week s where s.cabinet_id = f.cabinet_id and s.wk = f.wk) end
    order by random() limit 1`;
  if (!c) return "всё загружено";
  const [{ token }] = await sql`select get_wb_token(${c.id}) as token`; if (!token) throw new Error(c.name + ": нет токена");
  const get = async (p: string) => { const r = await fetch(BASE + p, { headers: { Authorization: token }, signal: AbortSignal.timeout(60_000) }); if (!r.ok) throw new Error(`${c.name}, ${c.d1}: WB ${r.status}`); return r; };
  const task = (await (await get(`?dateFrom=${c.d1}&dateTo=${c.d2}`)).json())?.data?.taskId; if (!task) throw new Error(c.name + ": нет задания");
  let st = "";
  for (let i = 0; i < 9 && st !== "done"; i++) { await new Promise((ok) => setTimeout(ok, 6000)); st = (await (await get(`/tasks/${task}/status`)).json())?.data?.status; if (st === "canceled" || st === "purged") break; }
  if (st !== "done") throw new Error(`${c.name}, ${c.d1}: отчёт о хранении не готов (${st})`);
  const txt = await (await get(`/tasks/${task}/download`)).text(), by = new Map<string, number>(); let n = 0;
  for (const m of txt.matchAll(/\{[^{}]*\}/g)) { const r = JSON.parse(m[0]); if (r.warehousePrice === undefined) continue; n++; const k = `${r.nmId || 0}|${String(r.size ?? "").trim() || "0"}`; by.set(k, (by.get(k) ?? 0) + Number(r.warehousePrice)); }
  const all = txt.split('"warehousePrice"').length - 1; if (n !== all) throw new Error(`${c.name}, ${c.d1}: прочитано строк ${n} из ${all}`);
  const rows = [...by].map(([k, s]) => { const i = k.indexOf("|"); return { nm: k.slice(0, i), ts: k.slice(i + 1), s: Math.round(s * 100) / 100 }; });
  if (!rows.length) rows.push({ nm: "0", ts: "0", s: 0 });   // хранения не было: отмечаем неделю загруженной
  await sql`insert into wb_storage_week (cabinet_id, wk, nm_id, ts, amount) select ${c.id}::uuid, ${c.d1}::date, (e->>'nm')::bigint, e->>'ts', (e->>'s')::numeric from jsonb_array_elements(${JSON.stringify(rows)}::text::jsonb) e
    on conflict (cabinet_id, wk, nm_id, ts) do update set amount = excluded.amount`;
  return `${c.name}, ${c.d1}: строк ${rows.length}, сумма ${Math.round(rows.reduce((t, r) => t + r.s, 0))}`;
}

Deno.serve(async (req) => {
  const [{ ok }] = await sql`select check_cron_secret(${req.headers.get("x-cron-secret") ?? ""}) as ok`;
  if (!ok) return new Response("forbidden", { status: 403 });
  const u = new URL(req.url), cab = u.searchParams.get("cab"), wk = u.searchParams.get("wk");
  if (cab && !/^[0-9a-f-]{36}$/i.test(cab) || wk && !/^\d{4}-\d\d-\d\d$/.test(wk) || !cab !== !wk) return Response.json({ error: "args" }, { status: 400 });
  try { return Response.json({ storage: await load(cab, wk) }); }
  catch (e) { return Response.json({ error: String((e as Error).message ?? e).slice(0, 300) }, { status: 500 }); }
});
