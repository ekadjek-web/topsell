// TOPSELL — история продаж для «Плана продаж»: финотчёты WB за прошлые периоды (до 24 мес.) → итоги по дням и артикулам в plan_hist_daily.
// Один кабинет и один запрос за вызов (лимит WB 1/мин на кабинет, память функции). Окно 7 дней целиком перезаписывается, поэтому повтор безопасен. Заголовок x-cron-secret обязателен.
import postgres from "npm:postgres@3.4.5";
// deno-lint-ignore no-explicit-any
const sql: any = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 2 });
const WINDOW = 7, LIMIT = 100000, MONTHS_BACK = 24, EMPTY_STOP = 12;
const addDays = (d: string, n: number) => { const x = new Date(d + "T00:00:00Z"); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };
const n0 = (v: unknown) => Number(v) || 0;

// Разбор ответа по одной строке отчёта: весь ответ в память не помещается (до 50 МБ).
// deno-lint-ignore no-explicit-any
function splitter(on: (r: any) => void) {
  let buf = "", i = 0, depth = 0, base = -1, inStr = false, esc = false, start = -1;
  return (chunk: string) => {
    buf += chunk;
    for (; i < buf.length; i++) {
      const c = buf.charCodeAt(i);
      if (inStr) { if (esc) esc = false; else if (c === 92) esc = true; else if (c === 34) inStr = false; continue; }
      if (c === 34) { inStr = true; continue; }
      if (base < 0) { if (c === 91) base = 0; else if (c === 123) { base = 1; depth = 1; } continue; }
      if (c === 123) { if (depth === base) start = i; depth++; }
      else if (c === 125) { depth--; if (depth === base && start >= 0) { on(JSON.parse(buf.slice(start, i + 1))); start = -1; } }
    }
    const cut = start >= 0 ? start : i; buf = buf.slice(cut); i -= cut; if (start >= 0) start = 0;
  };
}

async function step(cab: string, token: string) {
  const [s] = await sql`select cursor from sync_state where cabinet_id = ${cab} and source = 'plan_hist'`;
  // deno-lint-ignore no-explicit-any
  const st: any = s?.cursor ?? {};
  if (!st.cutoff) {
    const [c] = await sql`select min(period_from)::text as d from fin_report_rows where cabinet_id = ${cab}`;
    if (!c?.d) return "нет основного финотчёта";
    st.cutoff = c.d; st.to = addDays(c.d, -1); st.empty = 0; st.floor = addDays(c.d, -MONTHS_BACK * 30); st.rows = 0;
  }
  const to = st.to, from = addDays(to, -(WINDOW - 1));
  const save = (x: Record<string, unknown>) => sql`insert into sync_state (cabinet_id, source, cursor, updated_at) values (${cab}, 'plan_hist', ${sql.json({ ...st, ...x, last_call: new Date().toISOString() })}, now())
    on conflict (cabinet_id, source) do update set cursor = excluded.cursor, updated_at = now()`;
  // отметка до запроса: если функция оборвётся, следующей пойдёт очередь другого кабинета
  await save({ error: `начато ${from}…${to}` });
  const res = await fetch("https://finance-api.wildberries.ru/api/finance/v1/sales-reports/detailed", { method: "POST",
    headers: { Authorization: token, "Content-Type": "application/json" }, body: JSON.stringify({ dateFrom: from, dateTo: to, limit: LIMIT, rrdId: 0 }) });
  if (res.status !== 200 && res.status !== 204) { const t = (await res.text()).slice(0, 200); await save({ error: `${res.status} ${t}` }); return `ошибка ${res.status}: ${t}`; }
  // deno-lint-ignore no-explicit-any
  const agg = new Map<string, any>(); let lo = "9", hi = "0", skipped = 0, total = 0;
  // deno-lint-ignore no-explicit-any
  const onRow = (r: any) => {
    total++;
    const day = String(r.rrDate ?? r.saleDt ?? "").slice(0, 10); if (day < lo) lo = day; if (day > hi) hi = day;
    if (day < from || day > to || String(r.dateFrom).slice(0, 10) >= st.cutoff) { skipped++; return; }
    const nm = n0(r.nmId), k = day + "|" + nm;
    const a = agg.get(k) ?? { cabinet_id: cab, day, nm_id: nm, buyouts: 0, returns: 0, revenue: 0, for_pay: 0, deliveries: 0, logistics: 0, other_wb: 0, ads: 0 };
    const doc = r.docTypeName, op = String(r.sellerOperName ?? ""), q = n0(r.quantity), comp = /компенсац/i.test(op), ded = n0(r.deduction);
    if (doc === "Продажа") { a.for_pay += n0(r.forPay); if (comp) a.revenue += n0(r.forPay); else { a.buyouts += q; a.revenue += n0(r.retailPriceWithDisc) * Math.max(q, 1) * (q ? 1 : 0); } }
    else if (doc === "Возврат") { a.for_pay -= n0(r.forPay); a.returns += q; a.revenue -= n0(r.retailPriceWithDisc) * (q ? Math.max(q, 1) : 0); }
    a.deliveries += n0(r.deliveryAmount); a.logistics += n0(r.deliveryService);
    a.other_wb += n0(r.penalty) + n0(r.paidStorage) + n0(r.paidAcceptance);
    if (ded) { if (/продвижение/i.test(String(r.bonusTypeName ?? ""))) a.ads += ded; else a.other_wb += ded; }
    agg.set(k, a);
  };
  if (res.status === 200 && res.body) {
    const push = splitter(onRow), dec = new TextDecoder();
    for await (const chunk of res.body) push(dec.decode(chunk, { stream: true }));
    push(dec.decode());
  }
  if (total >= LIMIT) { await save({ error: "строк больше лимита" }); return "строк больше лимита"; }
  const out = [...agg.values()];
  // deno-lint-ignore no-explicit-any
  await sql.begin(async (tx: any) => {
    await tx`delete from plan_hist_daily where cabinet_id = ${cab} and day between ${from} and ${to}`;
    for (let i = 0; i < out.length; i += 1000) await tx`insert into plan_hist_daily ${tx(out.slice(i, i + 1000))}`;
  });
  const empty = total ? 0 : n0(st.empty) + 1, next = addDays(from, -1), done = empty >= EMPTY_STOP || next < st.floor;
  await save({ to: next, empty, rows: n0(st.rows) + total, error: null, last_span: [lo, hi, total, skipped, out.length], ...(done ? { done_at: new Date().toISOString() } : {}) });
  return `${from}…${to}: строк ${total} (${lo}…${hi}), вне окна ${skipped}, записано ${out.length}`;
}

Deno.serve(async (req) => {
  const [{ ok }] = await sql`select check_cron_secret(${req.headers.get("x-cron-secret") ?? ""}) as ok`;
  if (!ok) return new Response("forbidden", { status: 403 });
  const rep: Record<string, string> = {};
  // очередь: кабинет, который дольше всех ждал; уже загруженные пропускаем
  const list = await sql`select c.id, c.name from cabinets c left join sync_state s on s.cabinet_id = c.id and s.source = 'plan_hist'
    where c.is_active and s.cursor->>'done_at' is null and coalesce((s.cursor->>'last_call')::timestamptz, '-infinity') < now() - interval '62 seconds'
    order by coalesce((s.cursor->>'last_call')::timestamptz, '-infinity'), c.name`;
  for (const c of list) {
    try { const [{ t }] = await sql`select get_wb_token(${c.id}) as t`; if (!t) { rep[c.name] = "нет токена"; continue; } rep[c.name] = await step(c.id, t); }
    catch (e) { rep[c.name] = "ошибка: " + String((e as Error).message ?? e).slice(0, 200); }
    if (rep[c.name] !== "нет основного финотчёта") break;
  }
  return new Response(JSON.stringify(rep), { headers: { "content-type": "application/json; charset=utf-8" } });
});
