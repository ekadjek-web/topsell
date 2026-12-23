-- План продаж · 1. Витрина фактов по дням (из финотчётов WB)
comment on table plan_hist_daily is 'План продаж: витрина фактов по дням и артикулам из финотчётов WB (вся история). До cutoff пишет функция plan-history, после — plan_fact_refresh() из fin_report_rows';
create index if not exists plan_hist_daily_day on plan_hist_daily(cabinet_id, day);

create or replace function plan_fact_refresh(p_force boolean default false) returns text language plpgsql security definer set search_path=public as $f$
declare c record; v_cut date; v_max bigint; v_st jsonb; v_out text := '';
begin
  for c in select id,name from cabinets where is_active loop
    select min(period_from), max(rrd_id) into v_cut, v_max from fin_report_rows where cabinet_id=c.id;
    continue when v_cut is null;
    select cursor into v_st from sync_state where cabinet_id=c.id and source='plan_fact';
    if not p_force and (v_st->>'max')::bigint = v_max and (v_st->>'cut')::date = v_cut then continue; end if;
    delete from plan_hist_daily where cabinet_id=c.id and day>=v_cut;
    insert into plan_hist_daily(cabinet_id,day,nm_id,buyouts,returns,revenue,for_pay,deliveries,logistics,other_wb,ads)
    select c.id, (operation_dt at time zone 'Europe/Moscow')::date d, coalesce(nm_id,0),
      coalesce(sum(quantity) filter (where doc_type='Продажа' and operation_name not ilike '%компенсац%'),0),
      coalesce(sum(quantity) filter (where doc_type='Возврат'),0),
      sum(case when doc_type='Продажа' and operation_name ilike '%компенсац%' then for_pay
               when doc_type='Продажа' then coalesce(r_rpwd,0)*quantity when doc_type='Возврат' then -coalesce(r_rpwd,0)*quantity else 0 end),
      sum(case when doc_type='Продажа' then for_pay when doc_type='Возврат' then -for_pay else 0 end),
      sum(coalesce(r_dlv,0)), sum(coalesce(delivery,0)),
      sum(coalesce(penalty,0)+coalesce(storage,0)+coalesce(acceptance,0)+case when coalesce(r_btn,'') ilike '%продвижение%' then 0 else coalesce(deduction,0) end),
      sum(case when r_btn ilike '%продвижение%' then coalesce(deduction,0) else 0 end)
    from fin_report_rows where cabinet_id=c.id group by 2,3;
    insert into sync_state(cabinet_id,source,cursor,updated_at) values(c.id,'plan_fact',jsonb_build_object('max',v_max,'cut',v_cut,'done_at',now()),now())
      on conflict (cabinet_id,source) do update set cursor=excluded.cursor, updated_at=now();
    v_out := v_out||c.name||' ';
  end loop;
  return coalesce(nullif(v_out,''),'без изменений');
end $f$;

-- факт по дням: финотчёт, а после последнего отчёта — оперативные выкупы (sales)
create or replace view plan_fact with (security_invoker=true) as
 with l as (select cabinet_id, max(day) d from plan_hist_daily group by 1)
 select h.cabinet_id,h.day,h.nm_id,h.buyouts-h.returns as qty,h.buyouts,h.returns,h.revenue,h.for_pay,h.deliveries,h.logistics,h.other_wb,h.ads,'fin'::text src from plan_hist_daily h
 union all
 select s.cabinet_id,(s.sale_dt at time zone 'Europe/Moscow')::date,s.nm_id,
   sum(case when s.is_return then -1 else 1 end)::int, count(*) filter (where not s.is_return)::int, count(*) filter (where s.is_return)::int,
   sum(case when s.is_return then -1 else 1 end*abs(s.price_with_disc)), sum(case when s.is_return then -1 else 1 end*abs(s.for_pay)),0,0,0,0,'op'
 from sales s join l on l.cabinet_id=s.cabinet_id
 where s.sale_dt >= ((l.d+1)::timestamp at time zone 'Europe/Moscow') group by 1,2,3;
revoke all on plan_fact from anon, authenticated;
revoke execute on function plan_fact_refresh(boolean) from public, anon, authenticated;
