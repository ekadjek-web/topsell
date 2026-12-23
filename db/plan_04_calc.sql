-- План продаж · 4. Распределение по дням, юнит-экономика, финансы, сборка прогноза

-- вес каждого дня: день недели (последние 12 недель кабинета) × форма месяца прошлого года (праздники и пики, по всем кабинетам)
create or replace function plan_days(p_cab uuid, p_asof date, p_from date, p_to date) returns table(day date, w numeric, dow_k numeric, shape_k numeric, shape_src text)
language sql stable security definer set search_path=public as $f$
 with d as (select g::date as day from generate_series(date_trunc('month',p_from), date_trunc('month',p_to)+interval '1 month'-interval '1 day', interval '1 day') g),
 r as (select extract(isodow from day)::int dw, sum(qty)::numeric q from plan_fact where cabinet_id=p_cab and nm_id<>0 and day>=p_asof-84 and day<p_asof group by 1),
 t as (select sum(q) s from r),
 dk as (select g dw, case when t.s>=200 then plan_clamp(coalesce(r.q,0)*7/t.s,.5,1.8) else 1 end k from generate_series(1,7) g cross join t left join r on r.dw=g),
 ly as (select day, sum(qty)::numeric q from plan_fact where nm_id<>0 and day<p_asof and day between (p_from-interval '14 month')::date and (p_to-interval '10 month')::date group by 1),
 s7 as (select d.day, (select sum(q) from ly where ly.day between (d.day-interval '1 year')::date-3 and (d.day-interval '1 year')::date+3)/7 q,
    exists(select 1 from ly where ly.day=(d.day-interval '1 year')::date-3) and exists(select 1 from ly where ly.day=(d.day-interval '1 year')::date+3) ok from d),
 sm as (select date_trunc('month',day) m, sum(q) q, avg(q) a, bool_and(ok) ok from s7 group by 1)
 select d.day, dk.k*case when sm.ok and sm.q>=200 then plan_clamp(s7.q/sm.a,.3,3) else 1 end, dk.k, case when sm.ok and sm.q>=200 then plan_clamp(s7.q/sm.a,.3,3) else 1 end,
   case when sm.ok and sm.q>=200 then 'прошлый год' else 'нет прошлого года' end
 from d join dk on dk.dw=extract(isodow from d.day)::int join s7 on s7.day=d.day join sm on sm.m=date_trunc('month',d.day) $f$;

-- последнее ручное значение
create or replace function plan_input(p_cab uuid, p_nm bigint, p_key text) returns text language sql stable set search_path=public as
$$ select value from plan_inputs where cabinet_id=p_cab and nm_id=p_nm and key=p_key order by at desc, id desc limit 1 $$;

-- юнит-экономика артикулов по финотчётам последних 8 недель; где продаж мало — среднее категории, потом кабинета (источник записан)
create or replace function plan_unit(p_cab uuid, p_asof date) returns table(nm_id bigint, unit jsonb) language sql stable security definer set search_path=public as $f$
 with e as (select max(day)+1 d from plan_hist_daily where cabinet_id=p_cab and day<p_asof),
 f as (select h.nm_id, sum(buyouts-returns) q, sum(revenue) rev, sum(for_pay) fp, sum(deliveries) dl, sum(logistics) lg from plan_hist_daily h, e where h.cabinet_id=p_cab and h.nm_id<>0 and h.day>=e.d-56 and h.day<e.d group by 1),
 o as (select h.nm_id, sum(other_wb) ow from plan_hist_daily h, e where h.cabinet_id=p_cab and h.day>=e.d-56 and h.day<e.d group by 1),
 st as (select sum(storage) s from fin_report_rows r, e where r.cabinet_id=p_cab and (r.operation_dt at time zone 'Europe/Moscow')::date>=e.d-56 and (r.operation_dt at time zone 'Europe/Moscow')::date<e.d),
 ad as (select a.nm_id, sum(a.sum) s, sum(views) v, sum(clicks) c, sum(orders) o, min(stat_date) d0 from ad_stats a, e where a.cabinet_id=p_cab and a.nm_id<>0 and a.stat_date>=e.d-56 and a.stat_date<e.d group by 1),
 p as (select p.nm_id, p.subject, coalesce(f.q,0) q, coalesce(f.rev,0) rev, coalesce(f.fp,0) fp, coalesce(f.dl,0) dl, coalesce(f.lg,0) lg, coalesce(ad.s,0) ads, coalesce(ad.v,0) v, coalesce(ad.c,0) c, coalesce(ad.o,0) ao
    from products p left join f on f.nm_id=p.nm_id left join ad on ad.nm_id=p.nm_id where p.cabinet_id=p_cab),
 s as (select subject, sum(q) q, sum(rev) rev, sum(fp) fp, sum(dl) dl, sum(lg) lg, sum(ads) ads from p where q>0 group by 1),
 c as (select sum(q) q, sum(rev) rev, sum(fp) fp, sum(dl) dl, sum(lg) lg, sum(ads) ads, (select coalesce(sum(ow),0) from o) ow, (select coalesce(s,0) from st) st from p),
 lp as (select h.nm_id, sum(revenue)/nullif(sum(buyouts-returns),0) pr from plan_hist_daily h where cabinet_id=p_cab and nm_id<>0 and day<p_asof group by 1 having sum(buyouts-returns)>=3),
 k as (select p.*, s.q sq, s.rev srev, s.fp sfp, s.dl sdl, s.lg slg, s.ads sads, c.q cq, c.rev crev, c.fp cfp, c.dl cdl, c.lg clg, c.ads cads, c.ow, c.st, cb.tax_rate, cb.tax_base,
    case when p.q>=10 and p.rev>0 then 'nm' when coalesce(s.q,0)>=20 and s.rev>0 then 'subject' when coalesce(c.q,0)>=20 and c.rev>0 then 'cabinet' end lv,
    lp.pr lpr, w.disc_price dp, (select price from purchase_prices pp where pp.cabinet_id=p_cab and pp.nm_id=p.nm_id and pp.valid_from<=p_asof order by valid_from desc limit 1) pp, plan_input(p_cab,p.nm_id,'cogs') mc
    from p left join s on s.subject=p.subject cross join c join cabinets cb on cb.id=p_cab left join lp on lp.nm_id=p.nm_id left join wb_prices w on w.cabinet_id=p_cab and w.nm_id=p.nm_id)
 select nm_id, jsonb_build_object(
   'price', round(coalesce(case when q>=5 then rev/q end, dp, lpr),2), 'price_src', case when q>=5 then 'финотчёт, 8 недель' when dp is not null then 'текущая цена на WB' when lpr is not null then 'финотчёт, прошлые продажи' end, 'price_now', dp,
   'comm', round(1-case lv when 'nm' then fp/rev when 'subject' then sfp/srev when 'cabinet' then cfp/crev end,4),
   'log', round(case lv when 'nm' then lg/q when 'subject' then slg/sq when 'cabinet' then clg/cq end,2),
   'buyout', round(plan_clamp(case lv when 'nm' then q::numeric/nullif(dl,0) when 'subject' then sq::numeric/nullif(sdl,0) when 'cabinet' then cq::numeric/nullif(cdl,0) end,.03,1),4),
   'econ_src', case lv when 'nm' then 'артикул' when 'subject' then 'среднее категории' when 'cabinet' then 'среднее кабинета' end,
   'storage', round(st/nullif(crev,0),5), 'other', round(greatest(0,ow-st)/nullif(crev,0),5),
   'cogs', coalesce(pp, mc::numeric), 'cogs_src', case when pp is not null then 'закупочные цены TOPSELL' when mc is not null then 'введено вручную' end,
   'tax_rate', tax_rate, 'tax_base', tax_base,
   'drr', round(plan_clamp(case when q>=10 and rev>0 then ads/rev when coalesce(srev,0)>0 then sads/srev when crev>0 then cads/crev end,0,.5),4), 'drr_src', case when q>=10 and rev>0 then 'артикул, 8 недель' when coalesce(srev,0)>0 then 'среднее категории' when crev>0 then 'среднее кабинета' end,
   'ad8', jsonb_build_object('spend',round(ads),'views',v,'clicks',c,'orders',ao,'rev',round(rev))) from k $f$;

-- одна формула финансов для прогноза, плана и утверждённого снимка. Вся выручка в ценах продавца после скидки
create or replace function plan_fin(u jsonb, p_qty numeric, p_price numeric, p_ads numeric) returns jsonb language sql immutable set search_path=public as $f$
 select jsonb_build_object('qty',p_qty,'orders',ceil(p_qty/nullif(b,0)),'orders_rev',round(ceil(p_qty/nullif(b,0))*p),'rev',round(rev),'price',p,'comm',round(rev*c),'log',round(p_qty*l),'storage',round(rev*s),'other',round(rev*o),'ads',round(p_ads),
   'payout',round(pay),'cogs',round(p_qty*cg),'tax',round(tax),'gross',round(rev-p_qty*cg),'margin',round(rev-p_qty*cg-rev*c-p_qty*l-rev*s-rev*o),'net',round(pay-p_qty*cg-tax),
   'profitability',round((pay-p_qty*cg-tax)/nullif(p_qty*cg,0)*100,1),'net_pct',round((pay-p_qty*cg-tax)/nullif(rev,0)*100,1),'drr',round(p_ads/nullif(rev,0)*100,1))
 from (select x.*, greatest(0,case when tb='payout' then pay else rev end)*tr tax from (select y.*, rev-rev*c-p_qty*l-rev*s-rev*o-p_ads pay from
   (select coalesce(p_price,(u->>'price')::numeric) p, p_qty*coalesce(p_price,(u->>'price')::numeric) rev, (u->>'comm')::numeric c,(u->>'log')::numeric l,(u->>'buyout')::numeric b,coalesce((u->>'storage')::numeric,0) s,coalesce((u->>'other')::numeric,0) o,(u->>'cogs')::numeric cg,coalesce((u->>'tax_rate')::numeric,0) tr,u->>'tax_base' tb) y) x) z $f$;

-- разложить объёмы месяцев на целые дни периода так, чтобы сумма сходилась
create or replace function plan_spread(p_months jsonb, p_days jsonb) returns int[] language plpgsql immutable set search_path=public as $f$
declare d jsonb; acc numeric := 0; prev numeric := 0; r int[] := '{}'; v numeric; begin
  for d in select * from jsonb_array_elements(p_days) loop
    acc := acc + coalesce((p_months->>(d->>'m'))::numeric,0)*(d->>'s')::numeric; v := round(acc); r := r || (v-prev)::int; prev := v; end loop;
  return r; end $f$;
-- доли дней внутри своего месяца (сумма по дням периода = 1 для каждого месяца)
create or replace function plan_days_json(p_cab uuid, p_asof date, p_from date, p_to date) returns jsonb language sql stable set search_path=public as $f$
 with d as (select *, to_char(day,'YYYY-MM') m from plan_days(p_cab,p_asof,p_from,p_to)), i as (select *, w/sum(w) over (partition by m) s, sum(w) over (partition by m) fw from d where day between p_from and p_to),
 f as (select m, sum(w) fm from d group by 1)
 select jsonb_agg(jsonb_build_object('d',i.day,'m',i.m,'s',round(i.s,6),'part',round(i.fw/f.fm,5),'dow',round(dow_k,3),'shape',round(shape_k,3),'src',shape_src) order by i.day) from i join f using(m) $f$;

-- модель новинок: темп аналогов после разгона × сезонность запроса × разгон, замеренный по запускам кабинета
create or replace function plan_new_model(p_cab uuid, p_asof date, p_nm bigint, p_launch date, p_analogs bigint[], p_from date, p_to date) returns jsonb language plpgsql stable security definer set search_path=public as $f$
declare v_subj text; v_q text; v_a bigint[]; v_r numeric[]; v_ramp numeric[]; v_m jsonb := '{}'; v_n int; b_mid numeric; b_lo numeric; b_hi numeric; P jsonb; v_src text := 'выбраны менеджером';
begin
  select prm into P from plan_algo where active limit 1;
  select p.subject, q.query into v_subj, v_q from products p left join plan_query q on q.cabinet_id=p.cabinet_id and q.nm_id=p.nm_id where p.cabinet_id=p_cab and p.nm_id=p_nm;
  if coalesce(array_length(p_analogs,1),0)>0 then v_a := p_analogs; else v_src := 'подобраны автоматически: та же категория, сначала тот же запрос';
    select array_agg(nm_id) into v_a from (select p.nm_id from products p join plan_query q on q.cabinet_id=p.cabinet_id and q.nm_id=p.nm_id
      join (select f.nm_id, min(day) fd, sum(qty) s from plan_fact f where cabinet_id=p_cab and day<p_asof and qty>0 group by 1) z on z.nm_id=p.nm_id and z.fd<=p_asof-60 and z.s>=10
      where p.cabinet_id=p_cab and p.subject=v_subj and p.nm_id<>p_nm order by (q.query=v_q) desc, z.fd desc limit 8) t; end if;
  if v_a is null then return jsonb_build_object('error','Нет аналогов с историей в этой категории: выберите аналоги вручную'); end if;
  -- темп аналога в дни 31–120 после старта, приведённый к средней частотности его запроса
  with fd as (select f.nm_id, min(day) d from plan_fact f where cabinet_id=p_cab and f.nm_id=any(v_a) and qty>0 group by 1),
  r as (select fd.nm_id, sum(qty)::numeric/nullif(sum(k.v),0) per from fd join generate_series(31,120) g on true join plan_query q on q.cabinet_id=p_cab and q.nm_id=fd.nm_id
     join lateral (select power(coalesce(freq_adj,freq),(P->>'season_pow')::numeric) v from plan_query_freq where query=q.query and month=date_trunc('month',fd.d+g)::date) k on true
     left join lateral (select sum(qty) qty from plan_fact f where f.cabinet_id=p_cab and f.nm_id=fd.nm_id and f.day=fd.d+g) f on true where fd.d+g<p_asof group by 1 having count(*)>=30)
  select array_agg(per order by per), count(*) into v_r, v_n from r where per is not null;
  if coalesce(v_n,0)=0 then return jsonb_build_object('error','У аналогов меньше двух месяцев продаж: темп после разгона не посчитать'); end if;
  select percentile_cont(.5) within group(order by x), percentile_cont(.25) within group(order by x), percentile_cont(.75) within group(order by x) into b_mid,b_lo,b_hi from unnest(v_r) x;
  if v_n<3 then b_lo := b_mid*.6; b_hi := b_mid*1.4; end if;
  -- разгон: средний темп недель 1–2, 3–4 к темпу дней 29–84 по всем запускам кабинета
  with fd as (select f.nm_id, min(day) d from plan_fact f where cabinet_id=p_cab and nm_id<>0 and qty>0 group by 1 having min(day)<=p_asof-84 and min(day)>(select min(day)+21 from plan_hist_daily where cabinet_id=p_cab)),
  s as (select (f.day-fd.d) n, sum(qty) q from fd join plan_fact f on f.cabinet_id=p_cab and f.nm_id=fd.nm_id and f.day between fd.d and fd.d+83 group by 1)
  select array[plan_clamp(coalesce(sum(q) filter (where n<14)/14/nullif(sum(q) filter (where n>=28)/56,0),.5),.1,1), plan_clamp(coalesce(sum(q) filter (where n>=14 and n<28)/14/nullif(sum(q) filter (where n>=28)/56,0),.8),.1,1.2)] into v_ramp from s;
  select jsonb_object_agg(to_char(m,'YYYY-MM'), jsonb_build_object('per',power(v,(P->>'season_pow')::numeric),'days',dd)) into v_m from (
    select ms::date as m, (select coalesce(freq_adj,freq) from plan_query_freq where query=v_q and month=(ms-interval '1 year')::date) v,
      (select coalesce(sum(case when g::date<p_launch then 0 when g::date-p_launch<14 then v_ramp[1] when g::date-p_launch<28 then v_ramp[2] else 1 end),0) from generate_series(ms, ms+interval '1 month'-interval '1 day', interval '1 day') g where g::date between p_from and p_to) dd
    from generate_series(date_trunc('month',p_from), date_trunc('month',p_to), interval '1 month') ms) x where v is not null;
  if v_m is null then return jsonb_build_object('error','Нет частотности главного запроса: подтвердите запрос'); end if;
  return jsonb_build_object('analogs',to_jsonb(v_a),'analogs_src',v_src,'n',v_n,'ramp',to_jsonb(v_ramp),'launch',p_launch,
    'lo',(select jsonb_object_agg(key,round((value->>'per')::numeric*(value->>'days')::numeric*b_lo,2)) from jsonb_each(v_m)),
    'base',(select jsonb_object_agg(key,round((value->>'per')::numeric*(value->>'days')::numeric*b_mid,2)) from jsonb_each(v_m)),
    'hi',(select jsonb_object_agg(key,round((value->>'per')::numeric*(value->>'days')::numeric*b_hi,2)) from jsonb_each(v_m)));
end $f$;
do $$ declare t text; begin foreach t in array array['plan_days(uuid,date,date,date)','plan_input(uuid,bigint,text)','plan_unit(uuid,date)','plan_days_json(uuid,date,date,date)','plan_new_model(uuid,date,bigint,date,bigint[],date,date)','plan_clamp(numeric,numeric,numeric)','plan_fin(jsonb,numeric,numeric,numeric)','plan_spread(jsonb,jsonb)','plan_immutable()'] loop
  execute 'revoke execute on function '||t||' from public, anon, authenticated'; end loop; end $$;
