-- weekly_pnl и product_weekly берут готовые итоги из fin_week и fin_week_nm (см. speed_01_fin_week.sql).
create or replace view weekly_pnl with (security_invoker = true) as
with fin as (
  select f.*, f.wk + 6 as wk_to, c.cogs, x.opex, cb.tax_rate, cb.tax_base as tax_mode,
    f.revenue - f.payout_goods as commission_acq,
    f.revenue - f.payout_goods + f.logistics + f.storage + f.acceptance + f.penalties + f.deductions as mp_expenses
  from fin_week f
  join cabinets cb on cb.id = f.cabinet_id
  cross join lateral (select coalesce(sum(n.cogs), 0) as cogs from fin_week_nm n where n.cabinet_id = f.cabinet_id and n.wk = f.wk) c
  cross join lateral (select coalesce(sum(o.amount), 0) as opex from operating_expenses o where o.cabinet_id = f.cabinet_id and o.period_from >= f.wk and o.period_from <= f.wk + 6) x
), calc as (
  select fin.*, round(case when tax_mode = 'payout' then revenue - mp_expenses else tax_base end * tax_rate, 0) as tax from fin
)
select cabinet_id, wk as period_from, wk_to as period_to, revenue, sales_qty, deliveries_qty, orders_qty,
  round(sales_qty::numeric / nullif(deliveries_qty, 0) * 100, 1) as buyout_pct,
  tax_base, revenue - mp_expenses as to_pay, compensations, mp_expenses,
  round(mp_expenses / nullif(revenue, 0) * 100, 1) as mp_share_pct,
  commission_acq, round(commission_acq / nullif(revenue, 0) * 100, 1) as commission_pct,
  logistics, logistics_sales, logistics_cancel, logistics_returns, storage, acceptance, penalties, deductions, ads,
  storage + acceptance + penalties + deductions as storage_and_other,
  cogs, tax, opex, revenue - mp_expenses - cogs - opex - tax as net_profit
from calc;

create or replace view product_weekly with (security_invoker = true) as
with a as (
  select cabinet_id, date_trunc('week', stat_date::timestamptz)::date as wk, nm_id, sum(sum) as ads
  from ad_stats where nm_id <> 0 group by 1, 2, 3
), x as (
  select f.*, coalesce(a.ads, 0) as ads, cb.tax_rate,
    f.payout_goods - f.logistics - f.other_wb - coalesce(a.ads, 0) as to_pay
  from fin_week_nm f
  join cabinets cb on cb.id = f.cabinet_id
  left join a on a.cabinet_id = f.cabinet_id and a.wk = f.wk and a.nm_id = f.nm_id
  where f.nm_id <> 0
)
select x.cabinet_id, x.wk as period_from, x.wk + 6 as period_to, x.nm_id, p.vendor_code, p.title, p.subject, p.photo_url,
  x.revenue, x.sales_qty, x.deliveries_qty,
  round(x.sales_qty::numeric / nullif(x.deliveries_qty, 0) * 100, 1) as buyout_pct,
  x.revenue - x.payout_goods as commission_acq, x.logistics, x.logistics_cancel, x.other_wb, x.ads, x.to_pay, x.cogs,
  round(greatest(x.to_pay, 0) * x.tax_rate, 0) as tax,
  x.to_pay - x.cogs - round(greatest(x.to_pay, 0) * x.tax_rate, 0) as net_profit,
  x.no_price
from x left join products p on p.cabinet_id = x.cabinet_id and p.nm_id = x.nm_id;
