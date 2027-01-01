-- Реклама по артикулам = удержание WB за продвижение (Эка, 2027-01-01: «удержание за рекламу 70 тыс, а в отчёте нет полной суммы»).
-- Удержание недели (fin_week.ads) делится по артикулам пропорционально статистике кампаний (ad_stats).
-- Если удержание меньше 60 % статистики (часть рекламы оплачена не из отчёта) или больше её вдвое (статистика ещё не догружена) — остаётся сама статистика.
create or replace view ads_week_nm with (security_invoker = true) as
with s as (
  select cabinet_id, date_trunc('week', stat_date::timestamptz)::date as wk, nm_id, sum(sum) as stat
  from ad_stats where nm_id <> 0 group by 1, 2, 3
), t as (
  select s.*, sum(s.stat) over (partition by s.cabinet_id, s.wk) as tot from s
)
select t.cabinet_id, t.wk, t.nm_id, t.stat,
  case when t.tot > 0 and f.ads between t.tot * 0.6 and t.tot * 2 then t.stat * f.ads / t.tot else t.stat end as ads
from t join fin_week f on f.cabinet_id = t.cabinet_id and f.wk = t.wk;

-- товар, у которого за неделю была только реклама (без продаж и доставок), тоже попадает в таблицу
create or replace view product_weekly with (security_invoker = true) as
with s as (
  select cabinet_id, wk, nm_id, sum(st) as st from storage_week_share group by 1, 2, 3
), b as (
  select f.cabinet_id, f.wk, f.nm_id, f.revenue, f.payout_goods, f.sales_qty, f.deliveries_qty, f.logistics, f.logistics_cancel, f.cogs, f.no_price, f.other_wb, a.ads
  from fin_week_nm f left join ads_week_nm a on a.cabinet_id = f.cabinet_id and a.wk = f.wk and a.nm_id = f.nm_id
  where f.nm_id <> 0
  union all
  select a.cabinet_id, a.wk, a.nm_id, 0::numeric, 0::numeric, 0::bigint, 0::numeric, 0::numeric, 0::numeric, 0::numeric, false, 0::numeric, a.ads
  from ads_week_nm a
  where a.ads >= 1 and not exists (select 1 from fin_week_nm f where f.cabinet_id = a.cabinet_id and f.wk = a.wk and f.nm_id = a.nm_id)
), x as (
  select b.cabinet_id, b.wk, b.nm_id, b.revenue, b.payout_goods, b.sales_qty, b.deliveries_qty, b.logistics, b.logistics_cancel, b.cogs, b.no_price,
    b.other_wb + coalesce(s.st, 0) as other_wb, s.st, coalesce(b.ads, 0) as ads, cb.tax_rate,
    b.payout_goods - b.logistics - b.other_wb - coalesce(s.st, 0) - coalesce(b.ads, 0) as to_pay
  from b join cabinets cb on cb.id = b.cabinet_id
  left join s on s.cabinet_id = b.cabinet_id and s.wk = b.wk and s.nm_id = b.nm_id
)
select x.cabinet_id, x.wk as period_from, x.wk + 6 as period_to, x.nm_id, p.vendor_code, p.title, p.subject, p.photo_url,
  x.revenue, x.sales_qty, x.deliveries_qty,
  round(x.sales_qty::numeric / nullif(x.deliveries_qty, 0) * 100, 1) as buyout_pct,
  x.revenue - x.payout_goods as commission_acq, x.logistics, x.logistics_cancel, x.other_wb, x.ads, x.to_pay, x.cogs,
  round(greatest(x.to_pay, 0) * x.tax_rate, 0) as tax,
  x.to_pay - x.cogs - round(greatest(x.to_pay, 0) * x.tax_rate, 0) as net_profit,
  x.no_price, x.st as storage
from x left join products p on p.cabinet_id = x.cabinet_id and p.nm_id = x.nm_id;

-- размеры («Отчёт», PDF «Детально») и «Артикулы за период» берут ту же сумму
do $$
declare d text; n text;
begin
  select pg_get_functiondef('app_product_sizes(uuid,date,date)'::regprocedure) into d;
  if position('ads_week_nm' in d) = 0 then
    n := regexp_replace(d, 'select date_trunc\(''week'', stat_date\)::date as wk, nm_id, sum\(sum\) as ads\s+from ad_stats where cabinet_id = p_cab and nm_id <> 0\s+and date_trunc\(''week'', stat_date\)::date between date_trunc\(''week'', p_from\)::date and p_to\s+group by 1, 2',
      'select wk, nm_id, ads from ads_week_nm where cabinet_id = p_cab and wk between date_trunc(''week'', p_from)::date and p_to');
    if n = d then raise exception 'app_product_sizes изменилась'; end if;
    execute n;
  end if;
  select pg_get_functiondef('app_article_period(uuid,date[])'::regprocedure) into d;
  if position('ads_week_nm' in d) = 0 then
    n := regexp_replace(d, 'select date_trunc\(''week'', stat_date::timestamptz\)::date wk, nm_id, sum\(sum\) ads from ad_stats\s+where cabinet_id = p_cab and nm_id <> 0 and stat_date >= [^\n]+ group by 1, 2',
      'select wk, nm_id, ads from ads_week_nm where cabinet_id = p_cab and wk = any(p_wks)');
    if n = d then raise exception 'app_article_period изменилась'; end if;
    execute n;
  end if;
end $$;

-- Самопроверка: у кампании есть списания, а статистики по артикулам нет → сборщик wb-sync перечитывает её у WB.
-- Причина пропуска: при подключении кабинета список кампаний строился до загрузки второй половины списаний.
create table if not exists ad_stats_heal_log (cabinet_id uuid not null references cabinets(id) on delete cascade, advert_id bigint not null, wk date not null,
  tries int not null default 1, last_at timestamptz not null default now(), primary key (cabinet_id, advert_id, wk));
alter table ad_stats_heal_log enable row level security;
revoke all on ad_stats_heal_log from anon, authenticated;

create or replace function ad_stats_heal() returns int language plpgsql security definer set search_path to 'public' as $f$
declare r record; n int := 0; q jsonb;
begin
  for r in
    with sp as (select cabinet_id, date_trunc('week', spend_date::timestamptz)::date wk, advert_id, sum(spend) s from ad_spend
        where spend_date <= current_date - 2 group by 1, 2, 3),
      st as (select cabinet_id, date_trunc('week', stat_date::timestamptz)::date wk, advert_id, sum(sum) s from ad_stats group by 1, 2, 3)
    select sp.cabinet_id, array_agg(distinct sp.advert_id) ids, array_agg(sp.advert_id) ai, array_agg(sp.wk) wi, min(sp.wk) f, least(max(sp.wk) + 6, current_date) l
    from sp join cabinets c on c.id = sp.cabinet_id and c.is_active
      join sync_state y on y.cabinet_id = sp.cabinet_id and y.source = 'adstats' and coalesce(jsonb_array_length(y.cursor->'queue'), 0) = 0
        and (y.cursor->>'built_at')::timestamptz > now() - interval '150 minutes'   -- сборщик сейчас не строит очередь сам
      left join st using (cabinet_id, wk, advert_id)
      left join ad_stats_heal_log h on h.cabinet_id = sp.cabinet_id and h.advert_id = sp.advert_id and h.wk = sp.wk
    where coalesce(st.s, 0) < sp.s * 0.7 and sp.s - coalesce(st.s, 0) > 300
      and (h.advert_id is null or (h.tries < 4 and h.last_at < now() - interval '20 hours'))
    group by 1
  loop
    -- до 50 кампаний и до 31 дня в одном запросе
    select jsonb_agg(jsonb_build_object('ids', g.ids, 'from', d::date, 'to', least(d::date + 30, r.l)) order by d) into q
    from generate_series(r.f::timestamp, r.l::timestamp, interval '31 days') d
      cross join (select jsonb_agg(u.id) ids from unnest(r.ids) with ordinality u(id, o) group by (u.o - 1) / 50) g;
    update sync_state set cursor = cursor || jsonb_build_object('queue', q) where cabinet_id = r.cabinet_id and source = 'adstats';
    insert into ad_stats_heal_log (cabinet_id, advert_id, wk) select r.cabinet_id, a, w from unnest(r.ai, r.wi) z(a, w)
      on conflict (cabinet_id, advert_id, wk) do update set tries = ad_stats_heal_log.tries + 1, last_at = now();
    n := n + 1;
  end loop;
  return n;
end $f$;
revoke all on function ad_stats_heal() from public, anon, authenticated;
select cron.schedule('topsell-ad-stats-heal', '11,41 * * * *', 'select ad_stats_heal()');
