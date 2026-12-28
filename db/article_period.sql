-- «Артикулы за период» (Эка, 2026-12-28): недельные итоги по размерам и отчёт за любой набор недель.
-- fin_week_sz заполняется вместе с fin_week_nm; итог по артикулу = сумма его размеров, поэтому строки отчёта читаются столько же раз, сколько раньше.
create table if not exists public.fin_week_sz (
  cabinet_id uuid not null references cabinets(id) on delete cascade, wk date not null, nm_id bigint not null, ts text not null,
  revenue numeric, payout_goods numeric, sales_qty bigint, returns_qty bigint, deliveries_qty numeric,
  logistics numeric, logistics_cancel numeric, penalties numeric, acceptance numeric, other_wb numeric, cogs numeric not null default 0,
  primary key (cabinet_id, wk, nm_id, ts));
alter table public.fin_week_sz enable row level security;
revoke all on public.fin_week_sz from anon, authenticated;

-- себестоимость: размеры, затем артикулы
create or replace function public.fin_week_costs(p_cab uuid, p_wks date[], p_nms bigint[]) returns void language sql set search_path to 'public' as $f$
  with g as (
    select date_trunc('week', f.period_from::timestamptz)::date wk, coalesce(f.nm_id, 0) nm, f.tech_size, f.operation_dt::date d,
      sum(case when f.doc_type = 'Продажа' then f.quantity when f.doc_type = 'Возврат' then -f.quantity else 0 end) q,
      bool_or(coalesce(f.doc_type in ('Продажа', 'Возврат'), false)) sd
    from fin_report_rows f
    where f.cabinet_id = p_cab and f.period_from is not null
      and (p_wks is null or (f.period_from >= (select min(x) from unnest(p_wks) x) and f.period_from < (select max(x) from unnest(p_wks) x) + 7
           and date_trunc('week', f.period_from::timestamptz)::date = any(p_wks)))
      and (p_nms is null or f.nm_id = any(p_nms))
    group by 1, 2, 3, 4
  ), z as (
    select g.wk, g.nm, coalesce(nullif(g.tech_size, ''), '0') ts, sum(g.q * coalesce(p.price, 0)) cogs, bool_or(g.sd and p.price is null) no_price
    from g left join lateral (select purchase_price_at(p_cab, g.nm, g.tech_size, g.d) price) p on true group by 1, 2, 3
  ), u as (
    update fin_week_sz t set cogs = z.cogs from z where t.cabinet_id = p_cab and t.wk = z.wk and t.nm_id = z.nm and t.ts = z.ts returning 1
  ), c as (
    select wk, nm, sum(cogs) cogs, bool_or(no_price) no_price from z group by 1, 2
  )
  update fin_week_nm t set cogs = c.cogs, no_price = c.no_price from c where t.cabinet_id = p_cab and t.wk = c.wk and t.nm_id = c.nm
$f$;

create or replace function public.fin_week_sz_fill(p_cab uuid, p_wks date[]) returns void language sql set search_path to 'public' as $f$
  insert into fin_week_sz (cabinet_id, wk, nm_id, ts, revenue, payout_goods, sales_qty, returns_qty, deliveries_qty, logistics, logistics_cancel, penalties, acceptance, other_wb)
  select p_cab, r.wk, coalesce(r.nm_id, 0), coalesce(nullif(r.tech_size, ''), '0'),
    sum(case when r.doc_type in ('Продажа', 'Возврат') and not r.is_comp then r.sgn * r.rpwd * greatest(r.quantity, 1) else 0 end) + sum(case when r.is_comp then r.for_pay else 0 end),
    sum(case when r.doc_type in ('Продажа', 'Возврат') then r.sgn * r.for_pay else 0 end),
    sum(case when r.doc_type = 'Продажа' and not r.is_comp then r.quantity else 0 end) - sum(case when r.doc_type = 'Возврат' then r.quantity else 0 end),
    sum(case when r.doc_type = 'Возврат' then r.quantity else 0 end),
    sum(coalesce(r.r_dlv, 0)), sum(r.delivery),
    sum(case when r.r_btn ilike '%при отмене%' then r.delivery else 0 end),
    sum(r.penalty), sum(r.acceptance), sum(r.penalty + r.storage + r.acceptance)
  from (select f.*, case when f.doc_type = 'Возврат' then -1 else 1 end sgn, f.operation_name ilike '%компенсац%' is_comp, coalesce(f.r_rpwd, 0) rpwd,
          date_trunc('week', f.period_from::timestamptz)::date wk
        from fin_report_rows f where f.cabinet_id = p_cab and f.period_from >= (select min(x) from unnest(p_wks) x) and f.period_from < (select max(x) from unnest(p_wks) x) + 7) r
  where r.wk = any(p_wks) group by r.wk, coalesce(r.nm_id, 0), coalesce(nullif(r.tech_size, ''), '0')
$f$;
revoke all on function public.fin_week_sz_fill(uuid, date[]) from public, anon, authenticated;

-- fin_week_refresh: вместо второго чтения строк отчёта артикулы складываются из размеров
do $$
declare d text; i int; j int;
begin
  select pg_get_functiondef('fin_week_refresh(uuid,date[])'::regprocedure) into d;
  if position('fin_week_sz' in d) = 0 then
    i := position('insert into fin_week_nm' in d); j := position('perform fin_week_costs' in d);
    if i = 0 or j < i then raise exception 'fin_week_refresh изменилась'; end if;
    d := substring(d for i - 1) || 'delete from fin_week_sz where cabinet_id = p_cab and wk = any(p_wks);
  perform fin_week_sz_fill(p_cab, p_wks);
  insert into fin_week_nm
  select cabinet_id, wk, nm_id, sum(revenue), sum(payout_goods), sum(sales_qty), sum(deliveries_qty), sum(logistics), sum(logistics_cancel), sum(other_wb), 0, false
  from fin_week_sz where cabinet_id = p_cab and wk = any(p_wks) group by 1, 2, 3;
  ' || substring(d from j);
    execute d;
  end if;
end $$;

-- отчёт за набор недель: артикулы (прибыль как в product_weekly) и их размеры (как в app_product_sizes)
create or replace function public.app_article_period(p_cab uuid, p_wks date[]) returns jsonb language sql stable security definer set search_path to 'public' as $f$
with p as (
  select nm_id, max(vendor_code) vc, max(title) title, sum(round(revenue)) rev, sum(sales_qty) sq, sum(deliveries_qty) dq, sum(round(logistics)) lg,
    sum(round(coalesce(storage, 0))) st, sum(round(ads)) ads, sum(round(net_profit)) np, bool_or(no_price) nop
  from product_weekly where cabinet_id = p_cab and period_from = any(p_wks) group by nm_id
), s as (
  select z.*, sum(greatest(z.sales_qty, 0)) over w nsq, sum(greatest(z.deliveries_qty, 0)) over w ndq, count(*) over w nn
  from fin_week_sz z where z.cabinet_id = p_cab and z.wk = any(p_wks) and z.nm_id <> 0 window w as (partition by z.wk, z.nm_id)
), a as (
  select date_trunc('week', stat_date::timestamptz)::date wk, nm_id, sum(sum) ads from ad_stats
  where cabinet_id = p_cab and nm_id <> 0 and stat_date >= (select min(x) from unnest(p_wks) x) and stat_date < (select max(x) from unnest(p_wks) x) + 7 group by 1, 2
), h as (
  select wk, nm_id, ts, sum(st) st from storage_week_share where cabinet_id = p_cab and wk = any(p_wks) group by 1, 2, 3
), x as (
  select s.*, coalesce(h.st, 0) st, c.tax_rate tr,
    round(case when coalesce(a.ads, 0) = 0 then 0 when nsq > 0 then a.ads * greatest(s.sales_qty, 0) / nsq when ndq > 0 then a.ads * greatest(s.deliveries_qty, 0) / ndq else a.ads / nn end, 0) ads
  from s join cabinets c on c.id = s.cabinet_id left join a on a.wk = s.wk and a.nm_id = s.nm_id left join h on h.wk = s.wk and h.nm_id = s.nm_id and h.ts = s.ts
), y as (
  select nm_id, ts, revenue, sales_qty, returns_qty, deliveries_qty, logistics, penalties, acceptance, cogs, tr, st, ads, payout_goods - logistics - other_wb - st - ads tp from x
  union all   -- размер за неделю не двигался, но лежал на складе: хранение входит в прибыль артикула
  select h.nm_id, h.ts, 0, 0, 0, 0, 0, 0, 0, 0, 0, h.st, 0, -h.st from h
  where exists (select 1 from s where s.wk = h.wk and s.nm_id = h.nm_id) and not exists (select 1 from s where s.wk = h.wk and s.nm_id = h.nm_id and s.ts = h.ts)
), z as (
  select nm_id, ts, sum(round(revenue)) rev, sum(sales_qty) sq, sum(returns_qty) rq, sum(deliveries_qty) dq, sum(round(logistics)) lg, sum(round(penalties)) pen,
    sum(round(acceptance)) acc, sum(round(st)) st, sum(ads) ads, sum(round(tp - cogs - round(greatest(tp, 0) * tr, 0))) np
  from y group by 1, 2
), zz as (
  select nm_id, sum(rq) rq, sum(pen) pen, jsonb_agg(jsonb_build_object('ts', ts, 'rev', rev, 'sq', sq, 'rq', rq, 'dq', dq, 'lg', lg, 'pen', pen, 'acc', acc, 'st', st, 'ads', ads, 'np', np) order by ts) sz
  from z group by 1
)
select jsonb_build_object(
  'nost', (select count(*) from unnest(p_wks) k where exists (select 1 from fin_week f where f.cabinet_id = p_cab and f.wk = k) and not exists (select 1 from wb_storage_week v where v.cabinet_id = p_cab and v.wk = k)),
  'rows', coalesce((select jsonb_agg(jsonb_build_object('nm', p.nm_id, 'vc', p.vc, 'title', p.title, 'rev', p.rev, 'sq', p.sq, 'rq', zz.rq, 'dq', p.dq, 'lg', p.lg, 'pen', zz.pen, 'st', p.st, 'ads', p.ads, 'np', p.np, 'nop', p.nop, 'sz', zz.sz) order by p.np desc)
    from p left join zz on zz.nm_id = p.nm_id), '[]'::jsonb))
$f$;
revoke all on function public.app_article_period(uuid, date[]) from public, anon, authenticated;
