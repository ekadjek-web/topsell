-- Данные сайта для ОДНОГО кабинета. Список cabinets при этом полный: он нужен для выбора кабинета.
-- Новый набор данных добавляйте сюда с условием cabinet_id = p_cab.
create FUNCTION public.feedback_summary(p_cab uuid)
 RETURNS json
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
with th(ord, name, re) as (values
  (1, 'Узкие рукава', 'рукав[а-яё]*.{0,25}(узк|мал|тесн|жм)|(узк|узковат)[а-яё]* рукав'),
  (2, 'Маломерит', 'мало?мер|моломер|маловат|тесн|не сход|не застег|жм[её]т|на размер больше|мал[аоы]? в'),
  (3, 'Большемерит', 'большемер|велик|великоват|висит|мешк|мешок|болта'),
  (4, 'Не подошёл размер', 'размер[а-яё]* не подош|не подош[её]?л[а-яё]* размер|ошиблась с размер|не угадала с размер'),
  (5, 'Тонкая ткань, синтетика', 'тонк|синтет|просвеч'),
  (6, 'Расходится по швам, рвётся', 'по шв|разош|разошл|располз|разлез|ползут|порв|рван|дыр'),
  (7, 'Качество пошива', 'нитк|строчк|не подшит|не прошит|пошив|криво|брак|не застегива'),
  (8, 'Катышки, линяет, садится', 'катыш|линя|усадк|сел[аио]? после|лохмат'),
  (9, 'Цвет / вид не как на фото', 'цвет|на фото|фото с реальн|не как фото|отлича|фасон не'),
  (10, 'Пересорт: прислали не то', 'не тот|не ту |не то |прислал|вместо|другой размер|бирк'),
  (11, 'Длина', 'коротк|длинн|на высоких|на мой рост'),
  (12, 'Цена завышена', 'цен[аеуы]|дорого|за такие деньги'),
  (13, 'Упаковка, мятый', 'пакет|упаков|скомкан|помят|мятый')
), f as (
  select cabinet_id, nm_id, vendor_code, rating, created_at, matching_size,
         lower(case when rating <= 3 then concat_ws(' ', text, cons) else coalesce(cons, '') end) t,
         case when rating <= 3 then concat_ws(' · ', nullif(trim(text), ''), nullif(trim(cons), '')) else trim(cons) end raw
  from wb_feedbacks where cabinet_id = p_cab and created_at > now() - interval '180 days'
), hits as (
  select f.*, th.ord, th.name from f join th on f.t ~ th.re
     or (th.name = 'Маломерит' and f.matching_size = 'smaller') or (th.name = 'Большемерит' and f.matching_size = 'bigger')
), per as (
  select cabinet_id, nm_id, name, min(ord) ord, count(*) n,
         (array_agg(left(regexp_replace(raw, '\s+', ' ', 'g'), 150) order by created_at desc) filter (where length(raw) > 5))[1:2] ex
  from hits group by 1, 2, 3
), base as (
  select cabinet_id, nm_id, max(vendor_code) vc, count(*) n, round(avg(rating)::numeric, 2) avg,
         count(*) filter (where rating <= 3) neg, count(*) filter (where created_at > now() - interval '30 days') n30,
         round(avg(rating) filter (where created_at > now() - interval '30 days')::numeric, 2) avg30,
         count(*) filter (where rating <= 3 and created_at > now() - interval '30 days') neg30,
         count(*) filter (where not answered) unans
  from wb_feedbacks where cabinet_id = p_cab group by 1, 2
)
select coalesce(json_agg(json_build_object('cabinet_id', b.cabinet_id, 'nm', b.nm_id, 'vc', b.vc, 'n', b.n, 'avg', b.avg, 'neg', b.neg, 'n30', b.n30, 'avg30', b.avg30, 'neg30', b.neg30, 'unans', b.unans,
  'th', (select coalesce(json_agg(json_build_object('t', p.name, 'n', p.n, 'ex', p.ex) order by p.n desc, p.ord), '[]') from per p where p.cabinet_id = b.cabinet_id and p.nm_id = b.nm_id))), '[]')
from base b
$function$;

create function public.app_cab_data(p_cab uuid) returns json language sql stable security definer set search_path to 'public' as $function$
select json_build_object(
 'cabinets', (select coalesce(json_agg(json_build_object('id', c.id, 'name', c.name, 'brand', (select p.brand from products p where p.cabinet_id = c.id and p.brand is not null group by p.brand order by count(*) desc limit 1)) order by c.name), '[]') from cabinets c where c.is_active),
 'weeks', (select coalesce(json_agg(w order by period_from), '[]') from (select cabinet_id, period_from, period_to, round(revenue) revenue, sales_qty, deliveries_qty, buyout_pct, round(tax_base) tax_base, round(to_pay) to_pay, round(compensations) compensations, round(mp_expenses) mp_expenses, round(commission_acq) commission_acq, round(logistics) logistics, round(logistics_sales) logistics_sales, round(logistics_cancel) logistics_cancel, round(logistics_returns) logistics_returns, round(storage) storage, round(acceptance) acceptance, round(penalties) penalties, round(deductions) deductions, round(cogs) cogs, round(tax) tax, round(opex) opex, round(net_profit) net_profit from weekly_pnl where cabinet_id = p_cab) w),
 'pulse', (select coalesce(json_agg(p order by day), '[]') from (select cabinet_id, day, orders_qty, round(orders_sum) orders_sum, cancels_qty, buyouts_qty, round(buyouts_sum) buyouts_sum, returns_qty, round(ads) ads, drr_pct from daily_pulse where cabinet_id = p_cab and day >= (now() at time zone 'Europe/Moscow')::date - 15) p),
 'products', (select coalesce(json_agg(x), '[]') from (select cabinet_id, period_from, nm_id, vendor_code, title, round(revenue) rev, sales_qty sq, deliveries_qty dq, round(commission_acq) com, round(logistics) lg, round(logistics_cancel) lc, round(other_wb) ow, round(ads) ads, round(cogs) cogs, round(tax) tax, round(net_profit) np, no_price from product_weekly where cabinet_id = p_cab) x),
 'sizes', (select coalesce(json_agg(z), '[]') from (select cabinet_id, nm_id, vendor_code, title, tech_size, stock, to_client, in_transit, sold_14d, per_day, days_cover, orders_30d, from_client from size_stock_plan where cabinet_id = p_cab and (stock > 0 or sold_14d > 0 or in_transit > 0 or orders_30d > 0)) z),
 'signals', (select coalesce(json_agg(s order by level desc, weight desc), '[]') from (select cabinet_id, level, kind, nm_id, tech_size, weight, message from signals where cabinet_id = p_cab) s),
 'adgoods', (select coalesce(json_agg(x), '[]') from (select cabinet_id, advert_id, json_agg(nm_id order by spend desc, views desc) filter (where direct) nms, count(*) filter (where not direct and orders > 0) other from (select cabinet_id, advert_id, nm_id, sum(sum) spend, sum(views) views, sum(orders) orders, bool_or(conversion_type = 'direct' and (views > 0 or sum > 0)) direct from ad_stats where cabinet_id = p_cab and nm_id <> 0 and stat_date >= (now() at time zone 'Europe/Moscow')::date - 14 group by 1, 2, 3) t group by 1, 2) x),
 'inwork', (select coalesce(json_agg(x), '[]') from (select cabinet_id, nm_id, tech_size, qty from supply_in_work where cabinet_id = p_cab) x),
 'sorders', (select coalesce(json_agg(x order by created_at desc), '[]') from (select o.id, o.cabinet_id, o.name, o.status, o.created_at, o.updated_at, (select sum(qty) from supply_order_items i where i.order_id = o.id) qty, (select json_agg(json_build_object('nm_id', i.nm_id, 'tech_size', i.tech_size, 'qty', i.qty)) from supply_order_items i where i.order_id = o.id) items from supply_orders o where o.cabinet_id = p_cab and (o.status not in ('done','cancelled') or o.updated_at > now() - interval '30 days')) x),
 'dims', (select coalesce(json_agg(x), '[]') from (select cabinet_id, nm_id, vendor_code, title, subject, dim_length, dim_width, dim_height, dim_weight, dim_valid, card_volume, measured_at, m_length, m_width, m_height, m_volume, m_photos->>0 m_photo, diff_pct, round(penalty) penalty, last_penalty from dims_check where cabinet_id = p_cab) x),
 'deductions', (select coalesce(json_agg(x order by dt_bonus desc), '[]') from (select d.cabinet_id, d.dt_bonus, d.nm_id, d.bonus_type, round(coalesce((select sum(f.penalty) from fin_report_rows f where f.cabinet_id = p_cab and f.penalty <> 0 and f.raw->>'shkId' = d.old_shk_id::text), d.bonus_summ)) summ, d.old_vendor_code, d.old_size, d.new_size, d.old_color, d.new_color, d.new_vendor_code, d.photo_urls from wb_deductions d where d.cabinet_id = p_cab and d.dt_bonus > now() - interval '180 days') x),
 'prices', (select coalesce(json_agg(x), '[]') from (select cabinet_id, nm_id, vendor_code, title, subject, price, valid_from from current_prices where cabinet_id = p_cab) x),
 'ads', (select coalesce(json_agg(a), '[]') from (select cabinet_id, day, advert_id, views, clicks, atbs, orders, spend, order_sum, goods from ads_daily where cabinet_id = p_cab) a),
 'hourly', (select coalesce(json_agg(h), '[]') from (select cabinet_id, day, hour, orders, orders_sum, cancels from orders_hourly where cabinet_id = p_cab) h),
 'lost', (select coalesce(json_agg(l order by days desc), '[]') from (select l.cabinet_id, l.srid, l.order_dt, l.nm_id, l.vendor_code, l.tech_size, l.price, l.days, o.barcode, o.warehouse, o.region, o.last_change_dt, cp.price cost, pr.title, pr.subject, (select round(avg(s.price_with_disc)) from sales s where s.cabinet_id = l.cabinet_id and s.nm_id = l.nm_id and not s.is_return and s.sale_dt > now() - interval '365 days') avg_price, (select count(*) from sales s where s.cabinet_id = l.cabinet_id and s.nm_id = l.nm_id and not s.is_return and s.sale_dt > now() - interval '365 days') n_sales from lost_orders l join orders o on o.cabinet_id = l.cabinet_id and o.srid = l.srid left join current_prices cp on cp.cabinet_id = l.cabinet_id and cp.nm_id = l.nm_id left join products pr on pr.cabinet_id = l.cabinet_id and pr.nm_id = l.nm_id where l.cabinet_id = p_cab) l),
 'uprice', (select coalesce(json_agg(x), '[]') from (select coalesce(w.cabinet_id, o.cabinet_id) cabinet_id, coalesce(w.nm_id, o.nm_id) nm_id, coalesce(p.vendor_code, w.vendor_code) vendor_code, coalesce(round(w.disc_price), o.price) price, w.updated_at price_at from (select distinct on (cabinet_id, nm_id) cabinet_id, nm_id, price_with_disc price from orders where cabinet_id = p_cab and not is_cancel and order_dt > now() - interval '60 days' order by cabinet_id, nm_id, order_dt desc) o full join (select * from wb_prices where cabinet_id = p_cab) w on w.cabinet_id = o.cabinet_id and w.nm_id = o.nm_id left join products p on p.cabinet_id = coalesce(w.cabinet_id, o.cabinet_id) and p.nm_id = coalesce(w.nm_id, o.nm_id) where o.nm_id is not null) x),
 'opex', (select coalesce(json_agg(x), '[]') from (select cabinet_id, period_from wk, kind, round(amount) amount from operating_expenses where cabinet_id = p_cab and kind is not null) x), 'stock_at', (select coalesce(json_agg(x), '[]') from (select cabinet_id, max(finished_at) at from sync_log where cabinet_id = p_cab and source = 'stocks' and status = 'ok' and coalesce(error, '') not like 'пропуск%' group by cabinet_id) x), 'adnm', (select coalesce(json_agg(x), '[]') from (select cabinet_id, stat_date d, advert_id a, nm_id nm, round(sum(sum), 2) s, sum(views) v, sum(clicks) c, sum(atbs) b, sum(orders) o, round(sum(sum_price)) os, round(coalesce(sum(sum) filter (where placement = 'search'), 0), 2) ss from ad_stats where cabinet_id = p_cab and stat_date >= (now() at time zone 'Europe/Moscow')::date - 35 group by 1, 2, 3, 4) x),
 'adverts', (select coalesce(json_agg(x), '[]') from (select cabinet_id, advert_id, name, status, payment_type, bid_type, created_at, nm_ids, placements from wb_adverts where cabinet_id = p_cab) x),
 'adclusters', (select coalesce(json_agg(x), '[]') from (select k.cabinet_id, k.query q, k.advert_id a, k.nm_id nm, case when k.day > m.mx - 7 then 'c' else 'p' end per, sum(k.views) v, sum(k.clicks) c, sum(k.atbs) b, sum(k.orders) o, round(sum(k.spend), 2) s, round(avg(k.avg_pos) filter (where k.avg_pos > 0), 1) pos, m.mx from wb_ad_clusters k join (select p_cab cabinet_id, max(day) mx from wb_ad_clusters where cabinet_id = p_cab) m using (cabinet_id) where k.cabinet_id = p_cab and k.day > m.mx - 14 group by 1, 2, 3, 4, 5, m.mx having sum(k.spend) > 0 or sum(k.clicks) > 0 or sum(k.orders) > 0) x),
 'adlimit', (select coalesce(json_agg(x), '[]') from (select cabinet_id, daily_limit from ad_limits where cabinet_id = p_cab) x),
 'addecisions', (select coalesce(json_agg(x), '[]') from (select id, cabinet_id, rec_key, nm_id, title, decision, effect, created_at from ad_decisions where cabinet_id = p_cab order by created_at desc limit 500) x), 'salesnm', (select coalesce(json_agg(x), '[]') from (select cabinet_id, (sale_dt at time zone 'Europe/Moscow')::date d, nm_id nm, round(sum(price_with_disc) filter (where not is_return)) b, count(*) filter (where not is_return) q, count(*) filter (where is_return) r from sales where cabinet_id = p_cab and sale_dt > now() - interval '100 days' group by 1, 2, 3) x),
 'salesw', (select coalesce(json_agg(x), '[]') from (select cabinet_id, date_trunc('week', (sale_dt at time zone 'Europe/Moscow'))::date wk, round(sum(price_with_disc) filter (where not is_return)) b, count(*) filter (where not is_return) q from sales where cabinet_id = p_cab group by 1, 2) x),
 'splan', (select coalesce(json_agg(x), '[]') from (select * from sales_plans where cabinet_id = p_cab) x), 'ordreg', (select coalesce(json_agg(x), '[]') from (select cabinet_id, nm_id nm, region r, count(*) n from orders where cabinet_id = p_cab and order_dt > now() - interval '28 days' and not is_cancel group by 1, 2, 3) x), 'ordregd', (select coalesce(json_agg(x), '[]') from (select cabinet_id, (order_dt at time zone 'Asia/Bishkek')::date d, extract(hour from order_dt at time zone 'Asia/Bishkek')::int h, region r, nm_id nm, count(*) n, round(sum(price_with_disc)) s from orders where cabinet_id = p_cab and order_dt > now() - interval '15 days' group by 1, 2, 3, 4, 5) x), 'shipwh', (select coalesce(json_agg(x), '[]') from (select cabinet_id, rows from ship_wh_cfg where cabinet_id = p_cab) x), 'mseason', (select coalesce(json_agg(x), '[]') from (select subject, max(query) q, min(wk) w0, array_agg(freq order by wk) f, array_agg(opp order by wk) o from market_season group by subject) x),
 'fbk', feedback_summary(p_cab),
 'bcodes', (select coalesce(json_agg(json_build_array(cabinet_id, nm_id, tech_size, barcode) order by nm_id, chrt_id), '[]') from product_sizes where cabinet_id = p_cab and barcode is not null),
 'bcart', (select coalesce(json_agg(json_build_array(cabinet_id, nm_id, vendor_code, title, brand, color, composition, country, subject)), '[]') from products where cabinet_id = p_cab and nm_id in (select nm_id from product_sizes where cabinet_id = p_cab)),
 'blabel', (select coalesce(json_agg(json_build_array(id,
     coalesce(label_seller, (select 'ИП ' || p[1] || coalesce(' ' || left(p[2], 1) || '.', '') || coalesce(' ' || left(p[3], 1) || '.', '') from regexp_split_to_array(trim(wb_seller_info->>'name'), '\s+') p where wb_seller_info->>'name' is not null)),
     label_address, coalesce(label_country, 'Кыргызстан'))), '[]') from cabinets where id = p_cab),
 'sppnm', (select coalesce(json_agg(x), '[]') from (
   select coalesce(o.cabinet_id, f.cabinet_id) cabinet_id, coalesce(o.nm, f.nm) nm, f.n,
     coalesce(o.spp, f.spp) spp, f.spp spp21, o.spp spp_now, o.fp, o.no, f.pwd, f.paid, f.last
   from (select cabinet_id, nm_id nm, count(*) n,
       round((sum(r_spp * retail_amount) / nullif(sum(retail_amount), 0))::numeric, 2) spp,
       round(avg(r_rpwd)) pwd, round(avg(retail_amount)) paid, max(operation_dt)::date last
     from fin_report_rows
     where cabinet_id = p_cab and doc_type = 'Продажа' and r_spp is not null and operation_dt > now() - interval '21 days' and retail_amount > 0
     group by 1, 2) f
   full join (select cabinet_id, nm_id nm, round(avg(spp), 1) spp, round(avg(finished_price)) fp, count(*) no
     from orders where cabinet_id = p_cab and order_dt > now() - interval '3 days' and spp > 0 and not is_cancel
     group by 1, 2) o on o.cabinet_id = f.cabinet_id and o.nm = f.nm) x),
 'comp', json_build_object(
   'req', (select coalesce(json_agg(r), '[]') from comp_req r where r.cabinet_id = p_cab),
   'own', (select coalesce(json_agg(o order by o.added_at), '[]') from (select cabinet_id, nm_id, added_at from comp_own where cabinet_id = p_cab and active) o),
   'match', (select coalesce(json_agg(m order by m.matched_d desc), '[]') from (select id, cabinet_id, own_nm, comp_nm, matched_d, own_before, own_after, comp_price, source, until from comp_match where cabinet_id = p_cab and matched_d > current_date - 14) m),
   'sugg', (select coalesce(json_agg(g order by g.own_nm, g.phd nulls last, g.proceeds30 desc nulls last), '[]') from (select cabinet_id, own_nm, nm, name, brand, price, orders30, proceeds30, rating, rel, phd, case when phd <= 18 then nullif(comp_attr_cmp(own_nm, nm), '{}'::jsonb) end am from comp_suggest where cabinet_id = p_cab and (phd is null or phd <= 18)) g),
   'sugghid', (select coalesce(json_agg(h), '[]') from (select cabinet_id, own_nm, count(*) n from comp_suggest where cabinet_id = p_cab and phd > 18 group by 1, 2) h),
   'phwait', (select coalesce(json_object_agg(own_nm::text, n), '{}') from (select g.own_nm, count(*) n from comp_suggest g where g.cabinet_id = p_cab and g.phd is null and not exists (select 1 from comp_photo p where p.nm = g.nm and (p.ok or p.tried_at > now() - interval '1 day')) group by 1) x),
   'watch', (select coalesce(json_agg(w order by w.added_at), '[]') from (select cabinet_id, comp_nm, own_nm, note, added_at, auto, match from comp_watch where cabinet_id = p_cab and active) w),
   'meta', (select coalesce(json_agg(m), '[]') from comp_meta m where m.nm in (select comp_nm from comp_watch where cabinet_id = p_cab and active union select own_nm from comp_watch where cabinet_id = p_cab and active and own_nm is not null union select nm_id from comp_own where cabinet_id = p_cab and active)),
   'daily', (select coalesce(json_agg(json_build_array(c.nm, c.d, c.price, c.qty, c.orders, c.rating, c.reviews, c.discount)), '[]') from comp_daily c where c.nm in (select comp_nm from comp_watch where cabinet_id = p_cab and active union select own_nm from comp_watch where cabinet_id = p_cab and active and own_nm is not null union select nm_id from comp_own where cabinet_id = p_cab and active) and c.d > current_date - 31)),
 'supplies', (select coalesce(json_agg(x order by coalesce(x.supply_date, x.create_date) desc), '[]') from (select cabinet_id, skey, supply_id, preorder_id, status_id, create_date, supply_date, fact_date, updated_date, coalesce(nullif(warehouse_name, ''), detail->>'warehouseName') warehouse, nullif(detail->>'transitWarehouseName', '') transit, coalesce(detail->>'boxTypeID', raw->>'boxTypeID') box_type_id, quantity, accepted_qty, ready_qty, unloading_qty, (detail->>'depersonalizedQuantity')::int deperson, (detail->>'discrepancies')::int discr, detail->>'rejectReason' reject, acceptance_cost, paid_coef, detail_at from wb_supplies where cabinet_id = p_cab and create_date > now() - interval '150 days') x),
 'sgoods', (select coalesce(json_agg(x), '[]') from (select g.cabinet_id, g.skey, g.barcode, g.nm_id, g.vendor_code, g.tech_size, g.quantity, g.accepted_qty, g.ready_qty from wb_supply_goods g join wb_supplies s on s.cabinet_id = g.cabinet_id and s.skey = g.skey where g.cabinet_id = p_cab and s.create_date > now() - interval '150 days') x),
 'tglinks', (select coalesce(json_agg(l order by l.posted_at desc), '[]') from (select l.posted_at, l.author, l.url, l.note, g.title from tg_links l join tg_groups g on g.chat_id = l.chat_id and g.approved order by l.posted_at desc limit 2000) l),
 'appeals', (select coalesce(json_agg(a), '[]') from (select cabinet_id, kind, ref, status, filed_at, ticket, refund, note from appeals where cabinet_id = p_cab) a),
 'recon', (select coalesce(json_agg(x order by x.pf), '[]') from (select cabinet_id, report_id, min(period_from) pf, max(period_to) pt, min(r_created) cd, (select t.bank_payment_sum from wb_report_totals t where t.report_id = fin_report_rows.report_id) wb_total,
   round(sum(case when doc_type = 'Продажа' then retail_amount when doc_type = 'Возврат' then -retail_amount else 0 end), 2) sales,
   round(sum(case when doc_type = 'Продажа' then for_pay when doc_type = 'Возврат' then -for_pay else 0 end), 2) for_pay,
   round(sum(delivery), 2) logistics, round(sum(storage), 2) storage, round(sum(penalty), 2) penalty, round(sum(acceptance), 2) acceptance, round(sum(deduction), 2) deduction
   from fin_report_rows where cabinet_id = p_cab group by cabinet_id, report_id) x),
 'penrows', (select coalesce(json_agg(x), '[]') from (select f.cabinet_id, date_trunc('week', f.period_from)::date wk, coalesce(f.raw->>'bonusTypeName', 'Штраф') reason, f.nm_id, f.raw->>'vendorCode' vc, f.raw->>'techSize' ts, f.raw->>'shkId' shk, f.raw->>'srid' srid, f.raw->>'sku' sku, f.raw->>'giId' gi, f.raw->>'reportId' rep, f.raw->>'rrdId' rrd, f.raw->>'rrDate' dt, f.raw->>'createDate' cd, f.raw->>'officeName' office, f.raw->>'subjectName' subj, round(f.penalty, 2) s, d.old_size, d.new_size, d.new_shk_id::text new_shk, d.photo_urls from fin_report_rows f left join wb_deductions d on d.cabinet_id = f.cabinet_id and d.old_shk_id::text = f.raw->>'shkId' where f.cabinet_id = p_cab and f.penalty <> 0) x),
 'penalties', (select coalesce(json_agg(x), '[]') from (select f.cabinet_id, date_trunc('week', f.period_from)::date wk, coalesce(f.raw->>'bonusTypeName', 'Штраф') reason, f.nm_id, p.vendor_code, count(*) n, round(sum(f.penalty)) s from fin_report_rows f left join products p on p.cabinet_id = f.cabinet_id and p.nm_id = f.nm_id where f.cabinet_id = p_cab and f.penalty <> 0 group by 1, 2, 3, 4, 5) x)
)
$function$;

create function public.app_cab_photos(p_cab uuid) returns json language sql stable security definer set search_path to 'public' as $function$
  select coalesce((select json_object_agg(k, v) from (
    select nm_id::text k, photo_thumb v from products
    where cabinet_id = p_cab and photo_thumb is not null and nm_id in (select nm_id from size_stock_plan where cabinet_id = p_cab and per_day > 0 union select nm_id from product_weekly where cabinet_id = p_cab
      union select nm_id from ad_stats where cabinet_id = p_cab and stat_date >= current_date - 14 union select nm_id from comp_own where cabinet_id = p_cab and active)
    union all
    select nm::text, photo from comp_photo where ok and nm in (select nm from comp_suggest where cabinet_id = p_cab and phd <= 18 union select comp_nm from comp_watch where cabinet_id = p_cab and active)) t), '{}')
$function$;

revoke all on function feedback_summary(uuid), app_cab_data(uuid), app_cab_photos(uuid) from public, anon, authenticated;

-- для сайта внутри Claude: без фото, с короткими кодами кабинетов; если кабинет не указан или выключен, берётся первый активный
create function public.app_cab_lite(p_cab uuid) returns text language plpgsql stable set search_path to 'public' as $function$
declare c uuid; t text; m json; r record;
begin
  select id into c from cabinets where is_active order by (id = p_cab) desc nulls last, name limit 1;
  if c is null then return '{"cabinets":[]}'; end if;
  t := app_cab_data(c)::text;
  select coalesce(json_object_agg('c' || rn, id), '{}') into m from (select id, row_number() over (order by id) rn from cabinets) q;
  for r in select id, 'c' || row_number() over (order by id) code from cabinets loop
    t := replace(t, '"' || r.id::text || '"', '"' || r.code || '"');
    if r.id = c then t := '{"cab":"' || r.code || '",' || substr(ltrim(t), 2); end if;
  end loop;
  t := replace(t, E', \n ', ',');
  return '{"cabmap":' || m::text || ',' || substr(t, 2);
end $function$;
revoke all on function app_cab_lite(uuid) from public, anon, authenticated;
