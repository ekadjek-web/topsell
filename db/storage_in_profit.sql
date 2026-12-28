-- Прибыль товара — с вычетом хранения (Эка, 2026-12-28). Хранение недели делится по товарам в storage_week_share (см. storage_week.sql).
-- Пока отчёт о хранении за неделю не загружен, хранение товара считается нулём.
create or replace view product_weekly with (security_invoker = true) as
with a as (
  select cabinet_id, date_trunc('week', stat_date::timestamptz)::date as wk, nm_id, sum(sum) as ads
  from ad_stats where nm_id <> 0 group by 1, 2, 3
), s as (
  select cabinet_id, wk, nm_id, sum(st) as st from storage_week_share group by 1, 2, 3
), x as (
  select f.cabinet_id, f.wk, f.nm_id, f.revenue, f.payout_goods, f.sales_qty, f.deliveries_qty, f.logistics, f.logistics_cancel, f.cogs, f.no_price,
    f.other_wb + coalesce(s.st, 0) as other_wb, s.st, coalesce(a.ads, 0) as ads, cb.tax_rate,
    f.payout_goods - f.logistics - f.other_wb - coalesce(s.st, 0) - coalesce(a.ads, 0) as to_pay
  from fin_week_nm f
  join cabinets cb on cb.id = f.cabinet_id
  left join a on a.cabinet_id = f.cabinet_id and a.wk = f.wk and a.nm_id = f.nm_id
  left join s on s.cabinet_id = f.cabinet_id and s.wk = f.wk and s.nm_id = f.nm_id
  where f.nm_id <> 0
)
select x.cabinet_id, x.wk as period_from, x.wk + 6 as period_to, x.nm_id, p.vendor_code, p.title, p.subject, p.photo_url,
  x.revenue, x.sales_qty, x.deliveries_qty,
  round(x.sales_qty::numeric / nullif(x.deliveries_qty, 0) * 100, 1) as buyout_pct,
  x.revenue - x.payout_goods as commission_acq, x.logistics, x.logistics_cancel, x.other_wb, x.ads, x.to_pay, x.cogs,
  round(greatest(x.to_pay, 0) * x.tax_rate, 0) as tax,
  x.to_pay - x.cogs - round(greatest(x.to_pay, 0) * x.tax_rate, 0) as net_profit,
  x.no_price, x.st as storage
from x left join products p on p.cabinet_id = x.cabinet_id and p.nm_id = x.nm_id;

do $$
declare d text; o text := 'round(payout - lg - ow - ads - cogs - round(greatest(payout - lg - ow - ads, 0) * tr, 0))';
begin
  select pg_get_functiondef('app_product_sizes(uuid,date,date)'::regprocedure) into d;
  if position('- sto -' in d) = 0 then
    if position(o in d) = 0 or position('(select tax_rate from cabinets where id = p_cab) as tr' in d) = 0 then raise exception 'нет места для хранения в app_product_sizes'; end if;
    d := replace(d, o, 'round(payout - lg - ow - sto - ads - cogs - round(greatest(payout - lg - ow - sto - ads, 0) * tr, 0))');
    d := replace(d, '(select tax_rate from cabinets where id = p_cab) as tr', '(select tax_rate from cabinets where id = p_cab) as tr, coalesce((select sum(v.st) from storage_week_share v where v.cabinet_id = p_cab and v.wk = w.wk and v.nm_id = w.nm_id and v.ts = w.ts), 0) as sto');
    execute d;
  end if;
end $$;
