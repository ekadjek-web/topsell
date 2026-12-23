-- Готовые недельные итоги финотчётов. Считаются в момент записи строк отчёта или закупочных цен,
-- поэтому сайт не пересчитывает все строки при каждом открытии. Реклама, налог и расходы подставляются в представлениях.
create table fin_week (
  cabinet_id uuid not null references cabinets(id) on delete cascade, wk date not null,
  revenue numeric, tax_base numeric, payout_goods numeric, compensations numeric, sales_qty bigint, deliveries_qty numeric,
  logistics numeric, logistics_sales numeric, logistics_cancel numeric, logistics_returns numeric,
  storage numeric, acceptance numeric, penalties numeric, deductions numeric, ads numeric, orders_qty bigint,
  primary key (cabinet_id, wk));
create table fin_week_nm (
  cabinet_id uuid not null references cabinets(id) on delete cascade, wk date not null, nm_id bigint not null,
  revenue numeric, payout_goods numeric, sales_qty bigint, deliveries_qty numeric,
  logistics numeric, logistics_cancel numeric, other_wb numeric, cogs numeric, no_price boolean,
  primary key (cabinet_id, wk, nm_id));
alter table fin_week enable row level security;
alter table fin_week_nm enable row level security;
revoke all on fin_week, fin_week_nm from anon, authenticated;
create index if not exists fin_report_rows_cabinet_id_nm_id_idx on fin_report_rows (cabinet_id, nm_id);

-- себестоимость и признак «нет цены» по артикулам; p_nms = null: все артикулы недель p_wks
create function fin_week_costs(p_cab uuid, p_wks date[], p_nms bigint[]) returns void language sql set search_path to 'public' as $f$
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
  ), c as (
    select g.wk, g.nm, sum(g.q * coalesce(p.price, 0)) cogs, bool_or(g.sd and p.price is null) no_price
    from g left join lateral (select purchase_price_at(p_cab, g.nm, g.tech_size, g.d) price) p on true group by 1, 2
  )
  update fin_week_nm t set cogs = c.cogs, no_price = c.no_price from c where t.cabinet_id = p_cab and t.wk = c.wk and t.nm_id = c.nm
$f$;

create function fin_week_refresh(p_cab uuid, p_wks date[]) returns void language plpgsql set search_path to 'public' as $f$
declare a date := (select min(x) from unnest(p_wks) x); b date := (select max(x) from unnest(p_wks) x) + 7;
begin
  if a is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('fin_week:' || p_cab, 0));
  delete from fin_week where cabinet_id = p_cab and wk = any(p_wks);
  delete from fin_week_nm where cabinet_id = p_cab and wk = any(p_wks);
  insert into fin_week
  select p_cab, r.wk,
    sum(case when r.doc_type in ('Продажа', 'Возврат') and not r.is_comp then r.sgn * r.rpwd * greatest(r.quantity, 1) else 0 end) + sum(case when r.is_comp then r.for_pay else 0 end),
    sum(case when r.doc_type in ('Продажа', 'Возврат') and not r.is_comp then r.sgn * r.retail_amount else 0 end),
    sum(case when r.doc_type in ('Продажа', 'Возврат') then r.sgn * r.for_pay else 0 end),
    sum(case when r.is_comp then r.for_pay else 0 end),
    sum(case when r.doc_type = 'Продажа' and not r.is_comp then r.quantity else 0 end) - sum(case when r.doc_type = 'Возврат' then r.quantity else 0 end),
    sum(coalesce(r.r_dlv, 0)), sum(r.delivery),
    sum(case when r.r_btn ilike 'К клиенту при продаже%' then r.delivery else 0 end),
    sum(case when r.r_btn ilike '%при отмене%' then r.delivery else 0 end),
    sum(case when r.operation_name = 'Логистика' and coalesce(r.r_btn, '') not ilike 'К клиенту при продаже%' and coalesce(r.r_btn, '') not ilike '%при отмене%' then r.delivery else 0 end),
    sum(r.storage), sum(r.acceptance), sum(r.penalty), sum(r.deduction),
    sum(case when r.r_btn ilike '%продвижение%' then r.deduction else 0 end),
    count(*) filter (where r.operation_name = 'Логистика' and coalesce(r.r_btn, '') not ilike 'От клиента%')
  from (select f.*, case when f.doc_type = 'Возврат' then -1 else 1 end sgn, f.operation_name ilike '%компенсац%' is_comp, coalesce(f.r_rpwd, 0) rpwd,
          date_trunc('week', f.period_from::timestamptz)::date wk
        from fin_report_rows f where f.cabinet_id = p_cab and f.period_from >= a and f.period_from < b) r
  where r.wk = any(p_wks) group by r.wk;
  insert into fin_week_nm
  select p_cab, r.wk, coalesce(r.nm_id, 0),
    sum(case when r.doc_type in ('Продажа', 'Возврат') and not r.is_comp then r.sgn * r.rpwd * greatest(r.quantity, 1) else 0 end) + sum(case when r.is_comp then r.for_pay else 0 end),
    sum(case when r.doc_type in ('Продажа', 'Возврат') then r.sgn * r.for_pay else 0 end),
    sum(case when r.doc_type = 'Продажа' and not r.is_comp then r.quantity else 0 end) - sum(case when r.doc_type = 'Возврат' then r.quantity else 0 end),
    sum(coalesce(r.r_dlv, 0)), sum(r.delivery),
    sum(case when r.r_btn ilike '%при отмене%' then r.delivery else 0 end),
    sum(r.penalty + r.storage + r.acceptance), 0, false
  from (select f.*, case when f.doc_type = 'Возврат' then -1 else 1 end sgn, f.operation_name ilike '%компенсац%' is_comp, coalesce(f.r_rpwd, 0) rpwd,
          date_trunc('week', f.period_from::timestamptz)::date wk
        from fin_report_rows f where f.cabinet_id = p_cab and f.period_from >= a and f.period_from < b) r
  where r.wk = any(p_wks) group by r.wk, coalesce(r.nm_id, 0);
  perform fin_week_costs(p_cab, p_wks, null);
end $f$;

-- строки отчёта записаны, изменены или удалены: пересчитать затронутые недели
create function fin_week_on_rows() returns trigger language plpgsql set search_path to 'public' as $f$
declare r record;
begin
  if tg_op = 'INSERT' then
    for r in select cabinet_id, array_agg(distinct date_trunc('week', period_from::timestamptz)::date) w from new_rows where period_from is not null group by 1 order by 1 loop
      perform fin_week_refresh(r.cabinet_id, r.w); end loop;
  elsif tg_op = 'DELETE' then
    for r in select cabinet_id, array_agg(distinct date_trunc('week', period_from::timestamptz)::date) w from old_rows where period_from is not null group by 1 order by 1 loop
      perform fin_week_refresh(r.cabinet_id, r.w); end loop;
  else   -- сборщик каждые 6 часов перечитывает последние 3 недели: строки без изменений пропускаем
    for r in with n as (select cabinet_id, period_from, rrd_id, operation_dt, nm_id, tech_size, doc_type, operation_name, quantity, retail_amount, for_pay, delivery, penalty, storage, acceptance, deduction, r_rpwd, r_dlv, r_btn from new_rows),
        o as (select cabinet_id, period_from, rrd_id, operation_dt, nm_id, tech_size, doc_type, operation_name, quantity, retail_amount, for_pay, delivery, penalty, storage, acceptance, deduction, r_rpwd, r_dlv, r_btn from old_rows),
        d as ((select * from n except select * from o) union all (select * from o except select * from n))
      select cabinet_id, array_agg(distinct date_trunc('week', period_from::timestamptz)::date) w from d where period_from is not null group by 1 order by 1 loop
      perform fin_week_refresh(r.cabinet_id, r.w); end loop;
  end if;
  return null;
end $f$;
create trigger fin_week_ins after insert on fin_report_rows referencing new table as new_rows for each statement execute function fin_week_on_rows();
create trigger fin_week_upd after update on fin_report_rows referencing old table as old_rows new table as new_rows for each statement execute function fin_week_on_rows();
create trigger fin_week_del after delete on fin_report_rows referencing old table as old_rows for each statement execute function fin_week_on_rows();

-- закупочные цены изменились: пересчитать себестоимость затронутых артикулов
create function fin_week_on_prices() returns trigger language plpgsql set search_path to 'public' as $f$
declare r record;
begin
  if tg_op = 'INSERT' then
    for r in select cabinet_id, array_agg(distinct nm_id) n from new_rows group by 1 order by 1 loop
      perform pg_advisory_xact_lock(hashtextextended('fin_week:' || r.cabinet_id, 0)); perform fin_week_costs(r.cabinet_id, null, r.n); end loop;
  elsif tg_op = 'DELETE' then
    for r in select cabinet_id, array_agg(distinct nm_id) n from old_rows group by 1 order by 1 loop
      perform pg_advisory_xact_lock(hashtextextended('fin_week:' || r.cabinet_id, 0)); perform fin_week_costs(r.cabinet_id, null, r.n); end loop;
  else
    for r in select cabinet_id, array_agg(distinct nm_id) n from (select cabinet_id, nm_id from new_rows union all select cabinet_id, nm_id from old_rows) x group by 1 order by 1 loop
      perform pg_advisory_xact_lock(hashtextextended('fin_week:' || r.cabinet_id, 0)); perform fin_week_costs(r.cabinet_id, null, r.n); end loop;
  end if;
  return null;
end $f$;
create trigger fin_week_price_ins after insert on purchase_prices referencing new table as new_rows for each statement execute function fin_week_on_prices();
create trigger fin_week_price_upd after update on purchase_prices referencing old table as old_rows new table as new_rows for each statement execute function fin_week_on_prices();
create trigger fin_week_price_del after delete on purchase_prices referencing old table as old_rows for each statement execute function fin_week_on_prices();

revoke all on function fin_week_costs(uuid, date[], bigint[]), fin_week_refresh(uuid, date[]), fin_week_on_rows(), fin_week_on_prices() from public, anon, authenticated;

select fin_week_refresh(cabinet_id, array_agg(distinct date_trunc('week', period_from::timestamptz)::date)) from fin_report_rows where period_from is not null group by cabinet_id;