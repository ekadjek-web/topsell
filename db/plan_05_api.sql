-- План продаж · 5. Действия модуля. Права проверяются здесь, в базе: кабинеты сотрудника, раздел «Продажи», право менять, утверждение — только руководитель

create or replace function plan_err(p_kind text, p_qty numeric) returns numeric language sql stable security definer set search_path=public as $f$
 -- типичная ошибка (WAPE) похожих прогнозов на прошедших месяцах: тот же вид модели и близкий объём
 with b as (select * from plan_backtest where algo_version=(select version from plan_algo where active limit 1)),
 x as (select sum(abs(fcst-fact))/nullif(sum(fact),0) e, count(*) n from b where kind=p_kind and case when p_qty<30 then fcst<30 when p_qty<100 then fcst>=30 and fcst<100 else fcst>=100 end),
 y as (select sum(abs(fcst-fact))/nullif(sum(fact),0) e, count(*) n from b where kind=p_kind)
 select plan_clamp(coalesce((select e from x where n>=15),(select e from y where n>=15),.6),.1,.9) $f$;

create or replace function plan_make_forecast(p_plan uuid, p_author text, p_reason text) returns uuid language plpgsql security definer set search_path=public as $f$
declare p plans; v_id uuid := gen_random_uuid(); v_asof date; v_days jsonb; v_part jsonb; v_algo plan_algo; r record; v_months jsonb; v_real jsonb; v_daily int[]; v_q int; v_lo int; v_hi int; v_e numeric; v_u jsonb; v_kind text; v_reasons jsonb; v_score int;
 v_nm jsonb; v_coefs jsonb; v_launch text; v_an text; v_ads numeric; v_tot jsonb;
begin
  select * into p from plans where id=p_plan for update; if not found then raise exception 'План не найден'; end if;
  select * into v_algo from plan_algo where active limit 1;
  v_asof := least((now() at time zone 'Europe/Moscow')::date, p.date_from);
  v_days := plan_days_json(p.cabinet_id, v_asof, p.date_from, p.date_to);
  select jsonb_object_agg(m,s) into v_part from (select x->>'m' m, max((x->>'part')::numeric) s from jsonb_array_elements(v_days) x group by 1) t;
  insert into plan_forecasts(id,plan_id,version,asof,date_from,date_to,algo_version,prm,sources,reason,created_by)
   values(v_id,p_plan,(select coalesce(max(version),0)+1 from plan_forecasts where plan_id=p_plan),v_asof,p.date_from,p.date_to,v_algo.version,v_algo.prm,
    jsonb_build_object('days',v_days,'fin_from',(select min(day) from plan_hist_daily where cabinet_id=p.cabinet_id),'fin_to',(select max(day) from plan_hist_daily where cabinet_id=p.cabinet_id and day<v_asof),
      'sales_at',(select max(updated_at) from sync_state where cabinet_id=p.cabinet_id and source='sales'),'freq_at',(select max(loaded_at) from plan_query_freq),'freq_to',(select max(month) from plan_query_freq where month<date_trunc('month',v_asof+10)),
      'ads_to',(select max(stat_date) from ad_stats where cabinet_id=p.cabinet_id)),p_reason,p_author);
  for r in select pr.nm_id, pr.subject, jsonb_agg(to_jsonb(mo) - 'nm_id' order by mo.m) ms, min(mo.kind) kind, max(mo.q30) q30, max(mo.q60) q60, max(mo.q90) q90, max(mo.l30) l30, max(mo.l90) l90, max(mo.own_yoy) oy, max(mo.query) query, max(mo.market_yoy) my,
     count(*) nmon, count(*) filter (where coalesce(mo.base_raw,0)>0) nbase, u.unit, pq.confirmed, exists(select 1 from plan_avail a where a.cabinet_id=p.cabinet_id and a.nm_id=pr.nm_id) av
    from products pr join plan_model(p.cabinet_id,v_asof,p.date_from,p.date_to) mo on mo.nm_id=pr.nm_id left join plan_unit(p.cabinet_id,v_asof) u on u.nm_id=pr.nm_id left join plan_query pq on pq.cabinet_id=pr.cabinet_id and pq.nm_id=pr.nm_id
    where pr.cabinet_id=p.cabinet_id and pr.nm_id=any(p.nms) group by pr.nm_id,pr.subject,u.unit,pq.confirmed loop
   v_reasons := '[]'; v_coefs := '{}'; v_kind := r.kind; v_u := r.unit; v_nm := null; v_lo := null; v_hi := null;
   if v_kind='new' then
     v_launch := plan_input(p.cabinet_id,r.nm_id,'launch_date'); v_an := plan_input(p.cabinet_id,r.nm_id,'analogs');
     if v_launch is null then v_real := '{}'; v_reasons := v_reasons || '"Новинка: укажите дату запуска, без неё прогноз не считается"'::jsonb;
     else v_nm := plan_new_model(p.cabinet_id,v_asof,r.nm_id,v_launch::date,case when coalesce(v_an,'')<>'' then string_to_array(v_an,',')::bigint[] end,p.date_from,p.date_to);
       v_coefs := v_nm; if v_nm ? 'error' then v_real := '{}'; v_reasons := v_reasons || to_jsonb(v_nm->>'error'); else v_real := v_nm->'base';
         select round(sum(value::numeric)) into v_lo from jsonb_each_text(v_nm->'lo'); select round(sum(value::numeric)) into v_hi from jsonb_each_text(v_nm->'hi');
         v_reasons := v_reasons || '"Новинка: расчёт по аналогам, точность проверить не на чем"'::jsonb; end if; end if;
   else select jsonb_object_agg(to_char((x->>'m')::date,'YYYY-MM'), (x->>'qty')::numeric*(v_part->>to_char((x->>'m')::date,'YYYY-MM'))::numeric) into v_real from jsonb_array_elements(r.ms) x; end if;
   v_daily := plan_spread(coalesce(v_real,'{}'),v_days); select coalesce(sum(x),0) into v_q from unnest(v_daily) x;
   if v_lo is null then v_e := plan_err(v_kind, v_q::numeric/greatest(r.nmon,1)); v_lo := floor(v_q*(1-v_e)); v_hi := ceil(v_q*(1+v_e)); else v_e := null; end if;
   v_lo := least(v_lo,v_q); v_hi := greatest(v_hi,v_q);
   -- надёжность 0–100: история, объём, устойчивость темпа, запрос, рынок, наличие
   v_score := round(case v_kind when 'ly' then 30.0*r.nbase/r.nmon when 'run' then 10 when 'hist' then 8 else 0 end + 20*least(1,r.q90/60.0)
     + case when r.q90>=10 then 15*(1-least(1,abs(ln(greatest(r.q30/30,.02)/greatest(r.q90/90,.02))))) else 0 end
     + case when r.query is null then 0 when r.confirmed then 15 else 10 end + case when r.my is not null then 10 else 0 end + case when r.av then 10 else 3 end);
   if v_kind='run' then v_reasons := v_reasons || '"Нет продаж в этом сезоне прошлого года: расчёт от текущего темпа и сезонности запроса"'::jsonb; end if;
   if v_kind='hist' then v_reasons := v_reasons || '"Сейчас не продаётся, прошлого года за эти месяцы нет: расчёт по своей истории в другие месяцы"'::jsonb; end if;
   if v_kind='ly' and r.nbase<r.nmon then v_reasons := v_reasons || '"Прошлый год есть не за все месяцы периода"'::jsonb; end if;
   if v_kind='ly' and r.q90<=0 then v_reasons := v_reasons || '"За последние 90 дней продаж нет: прогноз верен, только если товар снова будет в наличии"'::jsonb; end if;
   if v_kind<>'new' and r.q90<20 then v_reasons := v_reasons || '"Мало продаж за 90 дней, случайные колебания велики"'::jsonb; end if;
   if r.query is null then v_reasons := v_reasons || '"Нет главного запроса"'::jsonb; elsif not coalesce(r.confirmed,false) then v_reasons := v_reasons || '"Главный запрос подобран автоматически, подтвердите его"'::jsonb; end if;
   if v_u->>'cogs' is null then v_reasons := v_reasons || '"Нет себестоимости: прибыль не считается"'::jsonb; end if;
   if v_u->>'price' is null then v_reasons := v_reasons || '"Нет цены: выручка не считается"'::jsonb; end if;
   v_ads := round(coalesce(v_q*(v_u->>'price')::numeric*(v_u->>'drr')::numeric,0));
   if v_kind='new' then v_ads := v_ads + coalesce(plan_input(p.cabinet_id,r.nm_id,'launch_ads')::numeric,0); end if;
   select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('m',to_char((x->>'m')::date,'YYYY-MM'),'br',round((x->>'base_raw')::numeric),'b',round((x->>'base')::numeric,1),'ka',round((x->>'k_avail')::numeric,2),'kt',round((x->>'k_trend')::numeric,3),'km',round((x->>'k_market')::numeric,3),'kq',round((x->>'k_query')::numeric,3),
     'sk',round((x->>'season_k')::numeric,3),'dc',round(plan_decay((x->>'m')::date,v_asof,v_algo.prm),3),'qf',round((x->>'qty_formula')::numeric,1),'qr',round((x->>'qty_run')::numeric,1),'w',(x->>'w_formula')::numeric,'full',round((x->>'qty')::numeric,1)))) into v_months from jsonb_array_elements(r.ms) x;
   if v_kind<>'new' then select jsonb_strip_nulls(jsonb_build_object('q30',x->'q30','q60',x->'q60','q90',x->'q90','l30',x->'l30','l60',x->'l60','l90',x->'l90','own',round((x->>'own_yoy')::numeric,3),'prior',round((x->>'prior_yoy')::numeric,3),'rel',round((x->>'rel')::numeric,3),'rate',round((x->>'day_rate')::numeric,3),
     'my',round((x->>'market_yoy')::numeric,3),'qy',round((x->>'query_yoy')::numeric,3),'query',x->'query','fd',x->'first_day','err',round(v_e,3))) into v_coefs from jsonb_array_elements(r.ms) x limit 1; else v_coefs := v_coefs || jsonb_build_object('query',r.query,'my',round(r.my,3)); end if;
   insert into plan_forecast_items values(v_id,r.nm_id,v_kind,v_q,v_lo,v_hi,v_score,v_reasons,v_months,v_daily,v_coefs,coalesce(v_u,'{}'),v_ads,plan_fin(coalesce(v_u,'{}'),v_q,null,v_ads));
  end loop;
  update plans set forecast_id=v_id, updated_at=now() where id=p_plan;
  return v_id;
end $f$;

-- управляемый план = прогноз × рост + правки по артикулам
create or replace function plan_managed(p_plan uuid) returns table(nm_id bigint, months jsonb, daily int[], qty int, price numeric, ads numeric, drr numeric, growth numeric, supply_date date, over jsonb, fin jsonb) language sql stable security definer set search_path=public as $f$
 with p as (select * from plans where id=p_plan), fc as (select f.* from plan_forecasts f join p on p.forecast_id=f.id),
 dm as (select x->>'m' m, o::int i from fc, jsonb_array_elements(fc.sources->'days') with ordinality t(x,o)),
 a as (select i.nm_id, dm.m, sum(i.daily[dm.i]) q from plan_forecast_items i join fc on fc.id=i.forecast_id cross join dm group by 1,2),
 mm as (select a.nm_id, jsonb_object_agg(a.m, coalesce((e.qty_month->>a.m)::int, round(a.q*(1+coalesce(e.growth_pct,p.growth_pct)/100))::int)) months, sum(coalesce((e.qty_month->>a.m)::int, round(a.q*(1+coalesce(e.growth_pct,p.growth_pct)/100))::int))::int q
   from a cross join p left join plan_items e on e.plan_id=p.id and e.nm_id=a.nm_id group by 1),
 z as (select mm.*, i.daily ad, i.unit, i.ad_budget fa, i.qty fq, e.*, p.growth_pct pg, coalesce(e.price,(i.unit->>'price')::numeric) pr, coalesce(e.target_drr/100,(i.unit->>'drr')::numeric) dr, fc.sources->'days' ds
   from mm join fc on true join plan_forecast_items i on i.forecast_id=fc.id and i.nm_id=mm.nm_id cross join p left join lateral (select growth_pct g, qty_month ov, e0.price, e0.ad_budget ab, e0.target_drr, e0.supply_date sd from plan_items e0 where e0.plan_id=p.id and e0.nm_id=mm.nm_id) e on true),
 y as (select z.*, round(coalesce(ab, q*pr*dr + case when fq>0 or fa=0 then greatest(0,fa-coalesce(fq*(unit->>'price')::numeric*(unit->>'drr')::numeric,0)) else fa end, 0)) ads_f from z)
 select nm_id, months, plan_spread(months,ds), q, pr, ads_f, dr, coalesce(g,pg), sd, coalesce(ov,'{}'), plan_fin(unit,q,pr,ads_f) from y $f$;

create or replace function plan_totals(p_plan uuid) returns jsonb language sql stable security definer set search_path=public as $f$
 select jsonb_build_object('auto',(select jsonb_build_object('qty',sum(i.qty),'rev',sum((i.fin->>'rev')::numeric),'net',sum((i.fin->>'net')::numeric),'ads',sum(i.ad_budget)) from plan_forecast_items i join plans p on p.forecast_id=i.forecast_id where p.id=p_plan),
  'man',(select jsonb_build_object('qty',sum(qty),'rev',sum((fin->>'rev')::numeric),'net',sum((fin->>'net')::numeric),'ads',sum(ads),'nocogs',count(*) filter (where fin->>'net' is null and qty>0),'n',count(*)) from plan_managed(p_plan))) $f$;

create or replace function plan_state(p_plan uuid) returns jsonb language plpgsql stable security definer set search_path=public as $f$
declare p plans; v_today date := (now() at time zone 'Europe/Moscow')::date; v_fin date; v jsonb; n int; v_min date; v_nf date; v_lf date; v_lt date; v_ly jsonb;
begin
  select * into p from plans where id=p_plan; if not found then raise exception 'План не найден'; end if;
  select max(day), min(day) into v_fin, v_min from plan_hist_daily where cabinet_id=p.cabinet_id; n := p.date_to-p.date_from+1;
  -- сравнение: «сейчас» = последние 28 дней финотчётов, «прошлый год» = те же даты год назад (v_ly — весь кабинет: реклама в отчётах WB не разбита по артикулам)
  v_nf := greatest(v_fin-27, v_min); v_lf := (p.date_from-interval '1 year')::date; v_lt := (p.date_to-interval '1 year')::date;
  select jsonb_build_object('q',q,'rev',round(rv),'ads',case when ads>0 then round(ads) end,'net',case when ads>0 and q>0 and pq>=0.95*q then round(pay-cg*q/nullif(pq,0)-greatest(0,case when tb='payout' then pay else rv end)*tr) end) into v_ly
  from (select sum(h.buyouts-h.returns) q, sum(h.revenue) rv, sum(h.ads) ads, sum(h.for_pay-h.logistics-h.other_wb-h.ads) pay, sum(h.buyouts-h.returns) filter (where c.price is not null) pq, sum((h.buyouts-h.returns)*c.price) cg from plan_hist_daily h
    left join lateral (select pp.price from purchase_prices pp where pp.cabinet_id=h.cabinet_id and pp.nm_id=h.nm_id order by valid_from desc limit 1) c on true where h.cabinet_id=p.cabinet_id and h.day between v_lf and v_lt) x,
    (select coalesce(max((unit->>'tax_rate')::numeric),0) tr, max(unit->>'tax_base') tb from plan_forecast_items where forecast_id=p.forecast_id) t;
  with f as (select x.nm_id, x.day, sum(x.qty) q, sum(x.revenue) rv, sum(x.for_pay) fp, sum(x.logistics) lg, max(x.src) src, sum(x.returns) rt, sum(x.deliveries) dl from plan_fact x where x.cabinet_id=p.cabinet_id and x.nm_id=any(p.nms) and x.day between p.date_from and p.date_to and x.day<=v_today group by 1,2),
  fa as (select f.nm_id, jsonb_agg(jsonb_build_array(f.day-p.date_from,f.q,round(f.rv)) order by f.day) d, sum(q) q, round(sum(rv)) rv, sum(q) filter (where src='fin') qf, sum(rv) filter (where src='fin') rvf, sum(fp) filter (where src='fin') fpf, sum(lg) filter (where src='fin') lgf, sum(rt) rt, sum(dl) dl from f group by 1),
  ad as (select a.nm_id, sum(a.sum) s, sum(a.sum) filter (where a.stat_date<=v_fin) sf, sum(views) v, sum(clicks) c, sum(orders) o from ad_stats a where a.cabinet_id=p.cabinet_id and a.nm_id=any(p.nms) and a.stat_date between p.date_from and p.date_to group by 1),
  sb as (select s.nm_id, s.barcode, greatest(0,sum(case when is_return then -1 else 1 end)) q from sales s where s.cabinet_id=p.cabinet_id and s.nm_id=any(p.nms) and s.sale_dt>now()-interval '60 days' group by 1,2),
  st as (select z.nm_id, sum(stock) st, sum(in_transit) tr, sum(from_client) fr, jsonb_agg(jsonb_build_array(z.tech_size,z.stock,z.in_transit,coalesce(sb.q,0)) order by z.tech_size) sz from size_stock_plan z left join sb on sb.nm_id=z.nm_id and sb.barcode=z.barcode where z.cabinet_id=p.cabinet_id and z.nm_id=any(p.nms) group by 1),
  cn as (select h.nm_id, sum(h.buyouts-h.returns) q, round(sum(h.revenue)) rv, round(sum(h.revenue-h.for_pay)) cm, round(sum(h.logistics)) lg from plan_hist_daily h where h.cabinet_id=p.cabinet_id and h.nm_id=any(p.nms) and h.day between v_nf and v_fin group by 1),
  ca as (select a.nm_id, round(sum(a.sum)) s from ad_stats a where a.cabinet_id=p.cabinet_id and a.nm_id=any(p.nms) and a.stat_date between v_nf and v_fin group by 1),
  od as (select x.nm_id, jsonb_agg(jsonb_build_array(x.d-p.date_from,x.c) order by x.d) filter (where x.d between p.date_from and p.date_to) j, sum(x.c) filter (where x.d between v_nf and v_fin) o28 from (select o.nm_id, (o.order_dt at time zone 'Europe/Moscow')::date d, count(*) c from orders o where o.cabinet_id=p.cabinet_id and o.nm_id=any(p.nms) and o.order_dt>=(least(v_nf,p.date_from)-1)::timestamptz group by 1,2) x group by 1),
  ld as (select h.nm_id, jsonb_agg(jsonb_build_array(h.day-v_lf,h.buyouts-h.returns) order by h.day) j from plan_hist_daily h where h.cabinet_id=p.cabinet_id and h.nm_id=any(p.nms) and h.day between v_lf and v_lt and h.buyouts<>h.returns group by 1),
  cl as (select h.nm_id, coalesce(sum(h.buyouts-h.returns) filter (where h.day>=v_lf),0) q, round(coalesce(sum(h.revenue) filter (where h.day>=v_lf),0)) rv from plan_hist_daily h where h.cabinet_id=p.cabinet_id and h.nm_id=any(p.nms) and h.day<=v_lt group by 1),
  it as (select i.nm_id, jsonb_build_object('nm',i.nm_id,'vc',pr.vendor_code,'t',pr.title,'s',pr.subject,'kind',i.kind,'score',i.score,'why',i.reasons,'ms',i.months,'k',i.coefs,'u',i.unit,
     'a',jsonb_build_object('q',i.qty,'lo',i.lo,'hi',i.hi,'d',i.daily,'ads',i.ad_budget,'fin',i.fin),
     'f',jsonb_build_object('d',coalesce(fa.d,'[]'),'q',coalesce(fa.q,0),'rev',coalesce(fa.rv,0),'ret',fa.rt,'ads',round(coalesce(ad.s,0)),'v',ad.v,'c',ad.c,'o',ad.o,'qf',coalesce(fa.qf,0),'rvf',round(coalesce(fa.rvf,0)),'comm',round(coalesce(fa.rvf-fa.fpf,0)),'log',round(coalesce(fa.lgf,0)),'adsf',round(coalesce(ad.sf,0))),
     'st',jsonb_build_object('q',coalesce(st.st,0),'tr',coalesce(st.tr,0),'fr',coalesce(st.fr,0),'sz',coalesce(st.sz,'[]')),
     'c',jsonb_build_object('q',coalesce(cn.q,0),'rev',coalesce(cn.rv,0),'comm',coalesce(cn.cm,0),'log',coalesce(cn.lg,0),'ads',coalesce(ca.s,0),'lq',cl.q,'lrev',cl.rv,'ld',coalesce(ld.j,'[]')),'od',coalesce(od.j,'[]'),'on',coalesce(od.o28,0)) j
    from plan_forecast_items i left join cn on cn.nm_id=i.nm_id left join ca on ca.nm_id=i.nm_id left join cl on cl.nm_id=i.nm_id left join od on od.nm_id=i.nm_id left join ld on ld.nm_id=i.nm_id left join products pr on pr.cabinet_id=p.cabinet_id and pr.nm_id=i.nm_id left join fa on fa.nm_id=i.nm_id left join ad on ad.nm_id=i.nm_id left join st on st.nm_id=i.nm_id where i.forecast_id=p.forecast_id),
  mg as (select g.nm_id, jsonb_build_object('q',g.qty,'mm',g.months,'d',g.daily,'ads',g.ads,'price',g.price,'drr',g.drr,'g',g.growth,'sd',g.supply_date,'ov',g.over,'fin',g.fin) j from plan_managed(p_plan) g)
  select jsonb_build_object('plan',to_jsonb(p)-'nms'-'totals','n',n,'today',v_today,'fin_to',v_fin,
    'cmp',jsonb_build_object('nf',v_nf,'nt',v_fin,'nn',v_fin-v_nf+1,'lf',v_lf,'lt',v_lt,'min',v_min,'omin',(select (min(order_dt) at time zone 'Europe/Moscow')::date from orders where cabinet_id=p.cabinet_id),'all',(select coalesce(sum(buyouts) filter (where nm_id=any(p.nms)),0)>=0.95*coalesce(sum(buyouts),0) from plan_hist_daily where cabinet_id=p.cabinet_id and day between v_nf and v_fin),'lyd',(select coalesce(jsonb_agg(jsonb_build_array(z.day-v_lf,z.q) order by z.day),'[]') from (select day, sum(buyouts-returns) q from plan_hist_daily where cabinet_id=p.cabinet_id and day between v_lf and v_lt group by 1) z),'load',exists(select 1 from cabinets c left join sync_state z on z.cabinet_id=c.id and z.source='plan_hist' where c.id=p.cabinet_id and z.cursor->>'done_at' is null),'ly',v_ly),
    'fc',(select to_jsonb(f)-'prm' from plan_forecasts f where f.id=p.forecast_id),
    'items',(select jsonb_agg(it.j||jsonb_build_object('m',mg.j) order by (mg.j->>'q')::int desc, it.nm_id) from it join mg using(nm_id)),
    'versions',(select jsonb_agg(jsonb_build_object('id',f.id,'v',f.version,'at',f.created_at,'by',f.created_by,'asof',f.asof,'reason',f.reason,'algo',f.algo_version,'qty',(select sum(qty) from plan_forecast_items i where i.forecast_id=f.id),'rev',(select sum((fin->>'rev')::numeric) from plan_forecast_items i where i.forecast_id=f.id)) order by f.version desc) from plan_forecasts f where f.plan_id=p_plan),
    'changes',(select coalesce(jsonb_agg(jsonb_build_object('at',c.at,'by',c.author,'nm',c.nm_id,'f',c.field,'o',c.old_value,'n',c.new_value,'r',c.reason) order by c.id desc),'[]') from (select * from plan_changes where plan_id=p_plan order by id desc limit 1000) c),
    'approvals',(select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'at',a.at,'by',a.approved_by,'c',a.comment,'tot',a.snapshot->'totals') order by a.id desc),'[]') from plan_approvals a where a.plan_id=p_plan),
    'appr',(select a.snapshot->'items' from plan_approvals a where a.plan_id=p_plan order by a.id desc limit 1),
    'acc',plan_accuracy(p.cabinet_id)) into v;
  return v;
end $f$;

-- точность на прошедших месяцах
create or replace function plan_accuracy(p_cab uuid) returns jsonb language sql stable security definer set search_path=public as $f$
 with b as (select * from plan_backtest where cabinet_id=p_cab and algo_version=(select version from plan_algo where active limit 1)),
 m as (select 'all' g, null::text k, sum(fact) f, sum(fcst) p, sum(abs(fcst-fact)) e, avg(abs(fcst-fact)) mae, sum(abs(naive-fact)) filter (where naive is not null) ne, sum(fact) filter (where naive is not null) nf, count(*) n from b
  union all select 'subject',subject,sum(fact),sum(fcst),sum(abs(fcst-fact)),avg(abs(fcst-fact)),sum(abs(naive-fact)),sum(fact) filter (where naive is not null),count(*) from b group by 2
  union all select 'kind',kind,sum(fact),sum(fcst),sum(abs(fcst-fact)),avg(abs(fcst-fact)),sum(abs(naive-fact)),sum(fact) filter (where naive is not null),count(*) from b group by 2
  union all select 'month',to_char(month,'YYYY-MM'),sum(fact),sum(fcst),sum(abs(fcst-fact)),avg(abs(fcst-fact)),sum(abs(naive-fact)),sum(fact) filter (where naive is not null),count(*) from b group by 2
  union all select 'nm',nm_id::text,sum(fact),sum(fcst),sum(abs(fcst-fact)),avg(abs(fcst-fact)),sum(abs(naive-fact)),sum(fact) filter (where naive is not null),count(*) from b group by 2
  union all select 'tot',null,sum(f),sum(p),sum(abs(p-f)),avg(abs(p-f)),null,null,count(*) from (select asof,month,sum(fact) f,sum(fcst) p from b group by 1,2) t)
 select jsonb_build_object('algo',(select version from plan_algo where active limit 1),'run_at',(select max(run_at) from b),'rows',coalesce((select jsonb_agg(jsonb_build_object('g',g,'k',k,'fact',round(f),'fc',round(p),'wape',round(e/nullif(f,0)*100,1),'mae',round(mae,1),'bias',round((p-f)/nullif(f,0)*100,1),'naive',round(ne/nullif(nf,0)*100,1),'n',n)) from m where n>0),'[]')) $f$;

create or replace function plan_backtest_run(p_cab uuid, p_ver text default null) returns int language plpgsql security definer set search_path=public as $f$
declare v text := coalesce(p_ver,(select version from plan_algo where active limit 1)); PP jsonb; o date; n int := 0; k int; v_d0 date; v_last date;
begin
  select prm into PP from plan_algo where version=v; select min(day), max(day) into v_d0, v_last from plan_hist_daily where cabinet_id=p_cab;
  for o in select g::date from generate_series(date_trunc('month',v_last)-interval '8 month', date_trunc('month',v_last)-interval '1 month', interval '1 month') g loop
    continue when o < v_d0+45;
    insert into plan_backtest(cabinet_id,algo_version,asof,month,nm_id,subject,kind,fcst,naive,fact)
    select p_cab,v,o,m.m,m.nm_id,p.subject,m.kind,round(m.qty,2),case when m.bt_known then m.base_raw end,coalesce(f.q,0) from
      (select x.*, x.kind='ly' bt_known from plan_model(p_cab,o,o,(o+interval '3 month'-interval '1 day')::date,PP) x where x.kind<>'new') m join products p on p.cabinet_id=p_cab and p.nm_id=m.nm_id
      left join lateral (select greatest(0,sum(qty)) q from plan_fact x where x.cabinet_id=p_cab and x.nm_id=m.nm_id and x.day>=m.m and x.day<(m.m+interval '1 month')::date) f on true
      where (m.m+interval '1 month')::date-1<=v_last
    on conflict (cabinet_id,algo_version,asof,month,nm_id) do update set kind=excluded.kind,fcst=excluded.fcst,naive=excluded.naive,fact=excluded.fact,run_at=now();
    get diagnostics k = row_count; n := n+k;
  end loop; return n; end $f$;

create or replace function plan_products(p_cab uuid, p_from date, p_to date) returns jsonb language sql stable security definer set search_path=public as $f$
 with a as (select least((now() at time zone 'Europe/Moscow')::date,p_from) d), m as (select x.nm_id, min(kind) kind, max(q30) q30, max(q90) q90, max(base_total) b, max(first_day) fd, sum(qty) q from a, plan_model(p_cab,a.d,p_from,p_to) x group by 1),
 s as (select nm_id, sum(stock) st, sum(in_transit) tr from size_stock_plan where cabinet_id=p_cab group by 1), pc as (select distinct nm_id from purchase_prices where cabinet_id=p_cab)
 select coalesce(jsonb_agg(jsonb_build_object('nm',p.nm_id,'vc',p.vendor_code,'t',p.title,'s',p.subject,'kind',m.kind,'q30',m.q30,'q90',m.q90,'ly',m.b,'fc',round(m.q),'fd',m.fd,'st',coalesce(s.st,0),'tr',coalesce(s.tr,0),'query',q.query,'qc',q.confirmed,'cogs',pc.nm_id is not null or plan_input(p_cab,p.nm_id,'cogs') is not null,
   'launch',plan_input(p_cab,p.nm_id,'launch_date'),'analogs',plan_input(p_cab,p.nm_id,'analogs'),'lads',plan_input(p_cab,p.nm_id,'launch_ads')) order by m.q90 desc, m.b desc),'[]')
 from products p join m on m.nm_id=p.nm_id left join s on s.nm_id=p.nm_id left join pc on pc.nm_id=p.nm_id left join plan_query q on q.cabinet_id=p.cabinet_id and q.nm_id=p.nm_id where p.cabinet_id=p_cab $f$;

create or replace function plan_status(p_cab uuid) returns jsonb language sql stable security definer set search_path=public as $f$
 select jsonb_build_object('rows',jsonb_build_array(
  jsonb_build_object('n','Выкупы, выручка, комиссия, логистика','src','WB API, финотчёты','from',(select min(day) from plan_hist_daily where cabinet_id=p_cab),'to',(select max(day) from plan_hist_daily where cabinet_id=p_cab),'at',(select updated_at from sync_state where cabinet_id=p_cab and source='plan_fact'),'max_h',240),
  jsonb_build_object('n','История прошлого года','src','WB API, финотчёты прошлых периодов','from',(select min(day) from plan_hist_daily where cabinet_id=p_cab),'to',(select cursor->>'cutoff' from sync_state where cabinet_id=p_cab and source='plan_hist'),'at',(select updated_at from sync_state where cabinet_id=p_cab and source='plan_hist'),'done',(select cursor ? 'done_at' from sync_state where cabinet_id=p_cab and source='plan_hist'),'err',(select cursor->>'error' from sync_state where cabinet_id=p_cab and source='plan_hist')),
  jsonb_build_object('n','Выкупы после последнего отчёта','src','WB API, продажи','to',(select max((sale_dt at time zone 'Europe/Moscow')::date) from sales where cabinet_id=p_cab),'at',(select max(updated_at) from sync_state where cabinet_id=p_cab and source='sales'),'max_h',12),
  jsonb_build_object('n','Реклама по артикулам','src','WB API, продвижение','from',(select min(stat_date) from ad_stats where cabinet_id=p_cab),'to',(select max(stat_date) from ad_stats where cabinet_id=p_cab),'at',null),
  jsonb_build_object('n','Остатки и товар в пути','src','WB API, остатки и поставки','from',(select min(snapshot_date) from stock_snapshots where cabinet_id=p_cab),'to',(select max(snapshot_date) from stock_snapshots where cabinet_id=p_cab),'at',null),
  jsonb_build_object('n','Цены','src','WB API, цены','at',(select max(updated_at) from wb_prices where cabinet_id=p_cab),'max_h',24),
  jsonb_build_object('n','Частотность запросов по месяцам','src','Wildbox, загружается вручную','from',(select min(month) from plan_query_freq),'to',(select max(month) from plan_query_freq),'at',(select max(loaded_at) from plan_query_freq),'max_h',840),
  jsonb_build_object('n','Дни в наличии в прошлом году','src','Wildbox, загружается вручную','from',(select min(month) from plan_avail where cabinet_id=p_cab),'to',(select max(month) from plan_avail where cabinet_id=p_cab),'at',(select max(loaded_at) from plan_avail where cabinet_id=p_cab)),
  jsonb_build_object('n','Себестоимость','src','TOPSELL, закупочные цены','cnt',(select count(distinct nm_id) from purchase_prices where cabinet_id=p_cab),'of',(select count(*) from products where cabinet_id=p_cab),'man',(select count(distinct nm_id) from plan_inputs where cabinet_id=p_cab and key='cogs'))),
 'acc',plan_accuracy(p_cab),
 'season',(select jsonb_agg(jsonb_build_object('s',s.subject,'q',s.query,'v',(select jsonb_agg(jsonb_build_array(to_char(month,'YYYY-MM'),round(freq),freq_adj) order by month) from plan_query_freq f where f.query=s.query)) order by s.subject,s.query) from plan_subject_query s where s.subject in (select subject from products where cabinet_id=p_cab)),
 'queries',(select jsonb_agg(distinct query order by query) from plan_query_freq)) $f$;

create or replace function plan_item(p_plan uuid, p_nm bigint) returns jsonb language sql stable security definer set search_path=public as $f$
 with p as (select * from plans where id=p_plan), h as (select date_trunc('month',day)::date m, sum(qty) q, sum(buyouts) b, sum(returns) r, sum(revenue) rv, sum(deliveries) dl from plan_fact f, p where f.cabinet_id=p.cabinet_id and f.nm_id=p_nm group by 1),
 o as (select date_trunc('month',(order_dt at time zone 'Europe/Moscow'))::date m, count(*) n, count(*) filter (where is_cancel) c from orders t, p where t.cabinet_id=p.cabinet_id and t.nm_id=p_nm group by 1),
 a as (select date_trunc('month',stat_date)::date m, sum(sum) s, sum(views) v, sum(clicks) c, sum(orders) o from ad_stats t, p where t.cabinet_id=p.cabinet_id and t.nm_id=p_nm group by 1)
 select jsonb_build_object('hist',(select jsonb_agg(jsonb_build_object('m',to_char(m,'YYYY-MM'),'q',h.q,'ret',h.r,'rev',round(h.rv),'price',round(h.rv/nullif(h.q,0)),'dl',h.dl,'ord',o.n,'canc',o.c,'ads',round(a.s),'v',a.v,'c',a.c,'ao',a.o,'av',(select jsonb_build_array(in_stock_days,days) from plan_avail x,p where x.cabinet_id=p.cabinet_id and x.nm_id=p_nm and x.month=m)) order by m) from h left join o using(m) left join a using(m)),
  'q',(select jsonb_build_object('query',q.query,'source',q.source,'confirmed',q.confirmed,'author',q.author,'at',q.updated_at,'freq',(select jsonb_agg(jsonb_build_array(to_char(month,'YYYY-MM'),coalesce(freq_adj,freq)) order by month) from plan_query_freq f where f.query=q.query)) from plan_query q,p where q.cabinet_id=p.cabinet_id and q.nm_id=p_nm),
  'inputs',(select coalesce(jsonb_agg(jsonb_build_object('key',i.key,'v',i.value,'by',i.author,'at',i.at,'r',i.reason) order by i.id desc),'[]') from plan_inputs i,p where i.cabinet_id=p.cabinet_id and i.nm_id=p_nm),
  'acc',(select jsonb_agg(jsonb_build_object('asof',asof,'m',to_char(month,'YYYY-MM'),'fc',round(fcst),'fact',fact) order by month,asof) from plan_backtest b,p where b.cabinet_id=p.cabinet_id and b.nm_id=p_nm and algo_version=(select version from plan_algo where active limit 1)),
  'versions',(select jsonb_agg(jsonb_build_object('v',f.version,'at',f.created_at,'q',i.qty,'fin',i.fin) order by f.version) from plan_forecast_items i join plan_forecasts f on f.id=i.forecast_id where f.plan_id=p_plan and i.nm_id=p_nm)) $f$;

create or replace function plan_act(p_author text, p_owner boolean, p_edit boolean, p_cabs uuid[], p_action text, a jsonb) returns jsonb language plpgsql security definer set search_path=public as $f$
declare v_id uuid; p plans; v_nms bigint[]; v_nm bigint; v_old text; v_new text; v_f text; v_num numeric; v_reason text := left(btrim(coalesce(a->>'reason','')),500); v_cab uuid; v_d1 date; v_d2 date; k text; x jsonb;
begin
  if a ? 'id' then select * into p from plans where id=(a->>'id')::uuid; if not found or not p.cabinet_id=any(p_cabs) then raise exception 'Нет доступа к этому плану'; end if; v_cab := p.cabinet_id;
  elsif a ? 'cab' then v_cab := (a->>'cab')::uuid; if not v_cab=any(p_cabs) then raise exception 'Нет доступа к этому кабинету'; end if;
  elsif p_action<>'list' then raise exception 'Не указан план или кабинет'; end if;
  if p_action='list' then return (select jsonb_build_object('today',(now() at time zone 'Europe/Moscow')::date,'plans',coalesce(jsonb_agg(jsonb_build_object('id',pl.id,'cab',pl.cabinet_id,'cabn',c.name,'name',pl.name,'from',pl.date_from,'to',pl.date_to,'growth',pl.growth_pct,'status',pl.status,'manager',pl.manager,'by',pl.created_by,'at',pl.created_at,'n',array_length(pl.nms,1),'tot',pl.totals,
      'appr',(select x.snapshot->'totals' from plan_approvals x where x.plan_id=pl.id order by x.id desc limit 1),'fact',(select jsonb_build_object('qty',coalesce(sum(qty),0),'rev',round(coalesce(sum(revenue),0))) from plan_fact f where f.cabinet_id=pl.cabinet_id and f.nm_id=any(pl.nms) and f.day between pl.date_from and pl.date_to)) order by pl.created_at desc),'[]')) from plans pl join cabinets c on c.id=pl.cabinet_id where pl.cabinet_id=any(p_cabs) and (not a ? 'cab' or pl.cabinet_id=(a->>'cab')::uuid)); end if;
  if p_action='products' then return plan_products(v_cab,(a->>'from')::date,(a->>'to')::date); end if;
  if p_action='status' then return plan_status(v_cab); end if;
  if p_action='get' then return plan_state(p.id); end if;
  if p_action='item' then return plan_item(p.id,(a->>'nm')::bigint); end if;
  -- дальше только изменения
  if not (p_owner or p_edit) then raise exception 'У вас доступ только для просмотра'; end if;
  if p_action='create' then
    v_d1 := (a->>'from')::date; v_d2 := (a->>'to')::date; v_num := coalesce((a->>'growth')::numeric,0);
    if v_d1 is null or v_d2 is null or v_d2<v_d1 or v_d2-v_d1>370 then raise exception 'Проверьте период: от одного дня до года'; end if;
    if v_d2 > (now() at time zone 'Europe/Moscow')::date+366 then raise exception 'Период дальше года вперёд: базы прошлого года для него ещё нет'; end if;
    if v_num < -90 or v_num > 500 then raise exception 'Рост должен быть от −90%% до 500%%'; end if;
    select array_agg(nm_id) into v_nms from products where cabinet_id=v_cab and nm_id in (select t::bigint from jsonb_array_elements_text(a->'nms') t);
    if v_nms is null then raise exception 'Выберите хотя бы один товар этого кабинета'; end if;
    insert into plans(cabinet_id,name,date_from,date_to,growth_pct,nms,lead_days,safety_days,manager,created_by) values(v_cab,left(coalesce(nullif(btrim(a->>'name'),''),'План'),120),v_d1,v_d2,v_num,v_nms,plan_clamp(coalesce((a->>'lead')::numeric,21),1,180)::int,plan_clamp(coalesce((a->>'safety')::numeric,14),0,120)::int,nullif(left(btrim(coalesce(a->>'manager',p_author)),80),''),p_author) returning id into v_id;
    perform plan_make_forecast(v_id,p_author,'Первоначальный прогноз'); update plans set totals=plan_totals(v_id) where id=v_id;
    insert into plan_changes(plan_id,field,new_value,reason,author) values(v_id,'create',array_length(v_nms,1)||' товаров, рост '||v_num||'%','План создан',p_author);
    return jsonb_build_object('id',v_id); end if;
  if p_action='input_set' then
    k := a->>'key'; v_nm := (a->>'nm')::bigint; v_new := nullif(btrim(a->>'value'),'');
    if not exists(select 1 from products where cabinet_id=v_cab and nm_id=v_nm) then raise exception 'Нет такого артикула в кабинете'; end if;
    if k in ('cogs','launch_ads') and v_new is not null then if v_new::numeric<0 then raise exception 'Нужно число не меньше нуля'; end if; end if;
    if k='cogs' and not p_owner then raise exception 'Себестоимость вводит только руководитель'; end if;
    if k='launch_date' and v_new is not null then perform v_new::date; end if;
    if k='analogs' and v_new is not null then select string_agg(nm_id::text,',') into v_new from products where cabinet_id=v_cab and nm_id=any(string_to_array(replace(v_new,' ',''),',')::bigint[]) and nm_id<>v_nm; if v_new is null then raise exception 'Аналоги не найдены в этом кабинете'; end if; end if;
    if k='query' then if not exists(select 1 from plan_query_freq where query=v_new) then raise exception 'По этому запросу ещё нет частотности: выберите из списка'; end if;
      insert into plan_query(cabinet_id,nm_id,query,source,confirmed,author,updated_at) values(v_cab,v_nm,v_new,'manual',true,p_author,now()) on conflict (cabinet_id,nm_id) do update set query=excluded.query, source=case when plan_query.query=excluded.query then plan_query.source else 'manual' end, confirmed=true, author=excluded.author, updated_at=now(); end if;
    insert into plan_inputs(cabinet_id,nm_id,key,value,reason,author) values(v_cab,v_nm,k,v_new,nullif(v_reason,''),p_author);
    return '{"ok":true}'; end if;
  if p_action='query_confirm' then
    insert into plan_inputs(cabinet_id,nm_id,key,value,reason,author) select v_cab,nm_id,'query',query,'Подобранный запрос подтверждён',p_author from plan_query where cabinet_id=v_cab and not confirmed and nm_id in (select t::bigint from jsonb_array_elements_text(a->'nms') t);
    update plan_query set confirmed=true, author=p_author, updated_at=now() where cabinet_id=v_cab and not confirmed and nm_id in (select t::bigint from jsonb_array_elements_text(a->'nms') t);
    return '{"ok":true}'; end if;
  if p.id is null then raise exception 'Неизвестное действие'; end if;
  if p.status='archived' and p_action<>'restore' then raise exception 'План в архиве'; end if;
  if p_action in ('item_set','plan_set','reforecast') and v_reason='' then raise exception 'Укажите причину изменения'; end if;
  if p_action='item_set' then
    v_f := a->>'field'; if v_f not in ('growth','qty','price','ad_budget','drr','supply_date') then raise exception 'Неизвестное поле'; end if; v_new := nullif(btrim(a->>'value'),'');
    if v_f<>'supply_date' and v_new is not null then v_num := v_new::numeric; if (v_f='growth' and (v_num<-100 or v_num>1000)) or (v_f<>'growth' and v_num<0) or (v_f='drr' and v_num>100) or (v_f='price' and v_num=0) or v_num>1e9 then raise exception 'Недопустимое значение'; end if; end if;
    if v_f='qty' and (coalesce(a->>'month','')!~'^\d{4}-\d{2}$' or a->>'month'<to_char(p.date_from,'YYYY-MM') or a->>'month'>to_char(p.date_to,'YYYY-MM')) then raise exception 'Месяц вне периода плана'; end if;
    for v_nm in select t::bigint from jsonb_array_elements_text(a->'nms') t loop
      continue when not v_nm=any(p.nms);
      insert into plan_items(plan_id,nm_id) values(p.id,v_nm) on conflict do nothing;
      select case v_f when 'growth' then growth_pct::text when 'qty' then qty_month->>(a->>'month') when 'price' then price::text when 'ad_budget' then ad_budget::text when 'drr' then target_drr::text else supply_date::text end into v_old from plan_items where plan_id=p.id and nm_id=v_nm;
      update plan_items set growth_pct=case when v_f='growth' then v_num else growth_pct end, qty_month=case when v_f='growth' then '{}' when v_f='qty' and v_new is null then qty_month-(a->>'month') when v_f='qty' then qty_month||jsonb_build_object(a->>'month',round(v_num)) else qty_month end,
        price=case when v_f='price' then v_num else price end, ad_budget=case when v_f='ad_budget' then v_num when v_f='drr' then null else ad_budget end, target_drr=case when v_f='drr' then v_num else target_drr end, supply_date=case when v_f='supply_date' then v_new::date else supply_date end, updated_by=p_author, updated_at=now() where plan_id=p.id and nm_id=v_nm;
      if v_old is distinct from v_new then insert into plan_changes(plan_id,nm_id,field,old_value,new_value,reason,author) values(p.id,v_nm,v_f||case when v_f='qty' then ' '||(a->>'month') else '' end,v_old,v_new,v_reason,p_author); end if;
    end loop;
  elsif p_action='qty_set' then   -- количество на весь период по артикулам: {"артикул": штуки или null}; null = как в автопрогнозе
    if jsonb_typeof(a->'items') is distinct from 'object' then raise exception 'Не переданы количества'; end if;
    for k,v_new in select key,nullif(btrim(value),'') from jsonb_each_text(a->'items') loop
      v_nm := k::bigint; if not v_nm=any(p.nms) then raise exception 'Артикула % нет в этом плане',k; end if;
      v_num := round(v_new::numeric); if v_num<0 or v_num>1e6 then raise exception 'Количество должно быть от 0 до 1 000 000'; end if;
    end loop;
    for v_nm,v_old,x in select g.nm_id,g.qty::text,g.over from plan_managed(p.id) g where a->'items' ? g.nm_id::text loop
      v_new := nullif(btrim(a->'items'->>(v_nm::text)),''); v_num := round(v_new::numeric);
      insert into plan_items(plan_id,nm_id) values(p.id,v_nm) on conflict do nothing;
      if v_new is null then update plan_items set growth_pct=0, qty_month='{}', updated_by=p_author, updated_at=now() where plan_id=p.id and nm_id=v_nm;
      else -- по месяцам делим как автопрогноз, а если его нет, поровну по дням; сумма месяцев точно равна вписанному числу
        with ds as (select d->>'m' m, o::int i from plan_forecasts f, jsonb_array_elements(f.sources->'days') with ordinality t(d,o) where f.id=p.forecast_id),
        q as (select ds.m, sum(i.daily[ds.i])::numeric q, count(*)::numeric n from ds join plan_forecast_items i on i.forecast_id=p.forecast_id and i.nm_id=v_nm group by 1),
        c as (select m, round(v_num*sum(case when tq>0 then q/tq else n/tn end) over (order by m)) c from (select *, sum(q) over () tq, sum(n) over () tn from q) z)
        update plan_items set qty_month=(select jsonb_object_agg(m, c-pc) from (select m,c,coalesce(lag(c) over (order by m),0) pc from c) y), updated_by=p_author, updated_at=now() where plan_id=p.id and nm_id=v_nm;
      end if;
      insert into plan_changes(plan_id,nm_id,field,old_value,new_value,reason,author) values(p.id,v_nm,'total',v_old,v_new,coalesce(nullif(v_reason,''),'Количество вписано в план'),p_author);
    end loop;
  elsif p_action='plan_set' then
    v_f := a->>'field'; v_new := btrim(a->>'value');
    if v_f='growth' then if v_new::numeric<-90 or v_new::numeric>500 then raise exception 'Рост должен быть от −90%% до 500%%'; end if; v_old := p.growth_pct; update plans set growth_pct=v_new::numeric where id=p.id;
    elsif v_f='lead' then v_old := p.lead_days; update plans set lead_days=plan_clamp(v_new::numeric,1,180)::int where id=p.id;
    elsif v_f='safety' then v_old := p.safety_days; update plans set safety_days=plan_clamp(v_new::numeric,0,120)::int where id=p.id;
    elsif v_f='name' then v_old := p.name; update plans set name=left(v_new,120) where id=p.id and v_new<>'';
    elsif v_f='manager' then v_old := p.manager; update plans set manager=nullif(left(v_new,80),'') where id=p.id; else raise exception 'Неизвестное поле'; end if;
    insert into plan_changes(plan_id,field,old_value,new_value,reason,author) values(p.id,v_f,v_old,v_new,v_reason,p_author);
  elsif p_action='reforecast' then
    if (a->>'all')::boolean then update plans set nms=(select array_agg(nm_id) from products where cabinet_id=v_cab) where id=p.id; end if;
    perform plan_make_forecast(p.id,p_author,v_reason);
    insert into plan_changes(plan_id,field,old_value,new_value,reason,author) select p.id,'forecast',(max(version)-1)::text,max(version)::text,v_reason,p_author from plan_forecasts where plan_id=p.id;
  elsif p_action='review' then if p.status<>'draft' then raise exception 'На утверждение отправляют только черновик'; end if; update plans set status='review' where id=p.id; insert into plan_changes(plan_id,field,old_value,new_value,reason,author) values(p.id,'status',p.status,'review',coalesce(nullif(v_reason,''),'Отправлен на утверждение'),p_author);
  elsif p_action='approve' then if not p_owner then raise exception 'Утвердить план может только руководитель'; end if;
    insert into plan_approvals(plan_id,forecast_id,approved_by,comment,snapshot) select p.id,p.forecast_id,p_author,nullif(v_reason,''),jsonb_build_object('totals',plan_totals(p.id)->'man','growth',p.growth_pct,'lead',p.lead_days,'safety',p.safety_days,'items',(select jsonb_object_agg(g.nm_id,jsonb_build_object('q',g.qty,'mm',g.months,'d',g.daily,'ads',g.ads,'price',g.price,'drr',g.drr,'g',g.growth,'sd',g.supply_date,'fin',g.fin)) from plan_managed(p.id) g));
    update plans set status='approved' where id=p.id; insert into plan_changes(plan_id,field,old_value,new_value,reason,author) values(p.id,'status',p.status,'approved',coalesce(nullif(v_reason,''),'План утверждён'),p_author);
  elsif p_action in ('archive','restore') then if not (p_owner or p.created_by=p_author) then raise exception 'Убрать в архив может руководитель или автор плана'; end if;
    update plans set status=case when p_action='archive' then 'archived' else 'draft' end where id=p.id; insert into plan_changes(plan_id,field,old_value,new_value,reason,author) values(p.id,'status',p.status,case when p_action='archive' then 'archived' else 'draft' end,coalesce(nullif(v_reason,''),case when p_action='archive' then 'В архив' else 'Из архива' end),p_author);
  else raise exception 'Неизвестное действие'; end if;
  if p_action in ('item_set','qty_set','reforecast') or (p_action='plan_set' and v_f='growth') then update plans set status='draft' where id=p.id and status in ('approved','review'); end if;
  update plans set totals=plan_totals(p.id), updated_at=now() where id=p.id;
  return '{"ok":true}';
end $f$;

-- вход по коду (сайт github.io): права берутся из базы, а не из запроса
create or replace function plan_remote(p_code text, p_action text, p_args jsonb) returns jsonb language plpgsql security definer set search_path=public as $f$
declare m jsonb := team_auth(p_code)::jsonb; o boolean; s jsonb; begin
  if m is null then raise exception 'Код не найден или доступ отключён'; end if; o := m->>'role'='owner'; s := m->'perms'->'s';
  if not o and jsonb_typeof(s)='array' and not s ? 'sales' then raise exception 'Этот раздел вам не открыт'; end if;
  return plan_act(m->>'name',o,coalesce((m->'perms'->>'edit')::boolean,true),(select coalesce(array_agg(t::uuid),'{}') from jsonb_array_elements_text((m->'cabinets')) t),p_action,coalesce(p_args,'{}')); end $f$;
-- вход руководителя через Claude (коннектор базы)
create or replace function plan_local(p_action text, p_args jsonb) returns jsonb language sql security definer set search_path=public as $f$
 select plan_act('Руководитель',true,true,(select array_agg(id) from cabinets where is_active),p_action,coalesce(p_args,'{}')) $f$;
do $$ declare r record; begin for r in select oid::regprocedure s from pg_proc where pronamespace='public'::regnamespace and proname like 'plan\_%' loop execute 'revoke execute on function '||r.s||' from public, anon, authenticated'; end loop; end $$;

-- расписание: загрузка истории (после первой загрузки раз в 30 минут) и ежемесячная проверка точности
-- select cron.alter_job((select jobid from cron.job where jobname='plan-history'), schedule := '*/2 * * * *');  -- пока грузится история новых кабинетов; готовые кабинеты функция пропускает
-- select cron.schedule('plan-backtest-monthly','20 3 25 * *','select plan_backtest_run(id) from cabinets where is_active');
