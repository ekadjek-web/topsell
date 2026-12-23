-- План продаж · 2. Модель прогноза. Одна и та же функция считает прогноз и проверку на истории: p_asof отсекает всё, что стало известно позже.
create table if not exists plan_algo(version text primary key, prm jsonb not null, active boolean not null default false, note text, created_at timestamptz not null default now());
comment on table plan_algo is 'План продаж: версии алгоритма и его параметры';
alter table plan_algo enable row level security; revoke all on plan_algo from anon, authenticated;

create or replace function plan_clamp(x numeric, lo numeric, hi numeric) returns numeric language sql immutable set search_path=public as $$ select greatest(lo, least(hi, x)) $$;

-- остывание темпа: чем дальше месяц от даты расчёта, тем меньше доля сегодняшних товаров, которые ещё продаются в том же темпе (замерено проверкой на истории, не дальше трёх месяцев)
create or replace function plan_decay(p_m date, p_asof date, p_prm jsonb) returns numeric language sql immutable set search_path=public as $$ select power((p_prm->>'decay')::numeric, least(3, greatest(0, (p_m-p_asof)/30.4))) $$;

create or replace function plan_model(p_cab uuid, p_asof date, p_from date, p_to date, p_prm jsonb default null)
returns table(nm_id bigint, m date, kind text, base_raw numeric, base numeric, k_avail numeric, own_yoy numeric, prior_yoy numeric, rel numeric,
  k_trend numeric, k_market numeric, k_query numeric, season_k numeric, day_rate numeric, qty_formula numeric, qty_run numeric, w_formula numeric, qty numeric,
  q30 numeric, q60 numeric, q90 numeric, l30 numeric, l60 numeric, l90 numeric, first_day date, base_total numeric, query text, market_yoy numeric, query_yoy numeric)
language plpgsql stable security definer set search_path=public as $f$
#variable_conflict use_column
declare P jsonb := coalesce(p_prm,(select prm from plan_algo where active limit 1));
  v_lastm date := (date_trunc('month', p_asof + 10) - interval '1 month')::date;  -- последний месяц, по которому частотность уже известна
begin return query
with f as materialized (select x.nm_id, x.day, x.qty from plan_fact x where x.cabinet_id=p_cab and x.nm_id<>0 and x.day<p_asof and x.day>=p_asof-800),
hs as (select min(day) d0 from f),
-- своя история целиком: штук на единицу поискового спроса (для товаров, которые продавались, но не в этом сезоне)
fm as (select f.nm_id, date_trunc('month',day)::date m, greatest(0,sum(qty))::numeric q from f group by 1,2),
w as (select f.nm_id, min(day) filter (where qty>0) fd, greatest(0,sum(qty) filter (where day>=p_asof-14))::numeric q14,
   greatest(0,sum(qty) filter (where day>=p_asof-30))::numeric q30, greatest(0,sum(qty) filter (where day>=p_asof-60))::numeric q60, greatest(0,sum(qty) filter (where day>=p_asof-90))::numeric q90,
   greatest(0,sum(qty) filter (where day>=p_asof-364-30 and day<p_asof-364))::numeric l30, greatest(0,sum(qty) filter (where day>=p_asof-364-60 and day<p_asof-364))::numeric l60, greatest(0,sum(qty) filter (where day>=p_asof-364-90 and day<p_asof-364))::numeric l90
   from f group by 1),
ms as (select g::date m, (g+interval '1 month')::date - g::date days from generate_series(date_trunc('month',p_from), date_trunc('month',p_to), interval '1 month') g),
pr as (select p.nm_id, p.subject, q.query, coalesce(w.q14,0) q14, coalesce(w.q30,0) q30, coalesce(w.q60,0) q60, coalesce(w.q90,0) q90, coalesce(w.l30,0) l30, coalesce(w.l60,0) l60, coalesce(w.l90,0) l90, w.fd
   from products p left join w on w.nm_id=p.nm_id left join plan_query q on q.cabinet_id=p.cabinet_id and q.nm_id=p.nm_id where p.cabinet_id=p_cab),
ly as (select f.nm_id, ms.m, greatest(0,sum(qty))::numeric b from ms join f on f.day>=(ms.m-interval '1 year')::date and f.day<(ms.m-interval '1 year'+interval '1 month')::date group by 1,2),
qf as (select q.query, q.month, coalesce(q.freq_adj,q.freq) v from plan_query_freq q where q.month<=v_lastm),
qk as (select query, sum(v) filter (where month>v_lastm-interval '3 month') / nullif(sum(v) filter (where month>v_lastm-interval '15 month' and month<=v_lastm-interval '12 month'),0) yoy,
   count(*) filter (where month>v_lastm-interval '15 month' and month<=v_lastm-interval '12 month') n from qf group by 1),
mk as (select s.subject, exp(avg(ln(nullif(qk.yoy,0)))) yoy from plan_subject_query s join qk on qk.query=s.query and qk.n=3 group by 1),
-- сезонность запроса: частотность того же месяца год назад к средней за месяцы, где набран текущий темп (тоже год назад)
sb as (select query, sum(v*case when month=(v_lastm-interval '12 month')::date then .5 when month=(v_lastm-interval '13 month')::date then .3 when month=(v_lastm-interval '14 month')::date then .2 else 0 end) v from qf group by 1),
-- общая динамика «тех же товаров год к году»: категория кабинета → кабинет → рынок
tc as (select sum(q90) q, sum(l90) l from pr where l90>0),
ts as (select subject, sum(q90) q, sum(l90) l from pr where l90>0 group by 1),
b as (select pr.*, coalesce(mk.yoy,1) my, qk.yoy qy,
   case when coalesce(tc.l,0)>0 then ((tc.q/tc.l)*tc.l + plan_clamp(coalesce(mk.yoy,1),.5,1.6)*(P->>'n0_cab')::numeric)/(tc.l+(P->>'n0_cab')::numeric) else plan_clamp(coalesce(mk.yoy,1),.5,1.6) end cy, ts.q sq, ts.l sl
   from pr left join mk on mk.subject=pr.subject left join qk on qk.query=pr.query left join ts on ts.subject=pr.subject cross join tc),
c as (select b.*, plan_clamp((coalesce(b.sq,0)+b.cy*(P->>'n0_sub')::numeric)/(coalesce(b.sl,0)+(P->>'n0_sub')::numeric),.15,3) prior,
   case when l90>=5 then (.5*case when l30>=3 then least(q30/l30,6) else least(q90/l90,6) end + .3*case when l60>=4 then least(q60/l60,6) else least(q90/l90,6) end + .2*least(q90/l90,6)) end own,
   l90/(l90+(P->>'n0_nm')::numeric) r,
   -- темп: средние штуки в день за 14 и 30 дней; для недавно запущенных — по фактическим дням продаж
   case when fd is null then 0 else (P->>'w14')::numeric*q14/least(14,greatest(7,p_asof-fd)) + (1-(P->>'w14')::numeric)*q30/least(30,greatest(7,p_asof-fd)) end rate
   from b),
t as (select c.*, c.r*coalesce(c.own,c.prior)+(1-c.r)*c.prior tot from c),
x as (select t.*, ms.m, ms.days, ly.b base_raw,
   least((P->>'avail_cap')::numeric, case when a.in_stock_days>=5 then a.days::numeric/a.in_stock_days else 1 end) ka,
   sum(coalesce(ly.b,0)) over (partition by t.nm_id) bt,
   plan_clamp(coalesce(power(nullif(qs.v,0)/nullif(sb.v,0),(P->>'season_pow')::numeric),1),.15,(P->>'season_cap')::numeric) sk
   from t cross join ms left join ly on ly.nm_id=t.nm_id and ly.m=ms.m
   left join plan_avail a on a.cabinet_id=p_cab and a.nm_id=t.nm_id and a.month=(ms.m-interval '1 year')::date
   left join qf qs on qs.query=t.query and qs.month=(ms.m-interval '1 year')::date
   left join sb on sb.query=t.query),
y as (select x.*, coalesce(base_raw,0)*ka bs, plan_clamp(my,.5,1.6) km0,
   -- доля рынка, которую нужно учесть отдельно: чем надёжнее собственная динамика, тем меньше (она уже содержит рынок)
   plan_clamp(coalesce(power(nullif(qy,0)/nullif(my,0),(P->>'query_pow')::numeric*(1-r)),1),.7,1.4) kq from x),
z as (select y.*, power(km0,(P->>'market_pow')::numeric) km, plan_clamp(tot/power(km0,(P->>'market_pow')::numeric),.1,(P->>'trend_cap')::numeric) kt from y),
hp as (select fm.nm_id, sum(fm.q)/nullif(sum(power(qf.v,(P->>'season_pow')::numeric)),0) per from fm join plan_query q on q.cabinet_id=p_cab and q.nm_id=fm.nm_id
   join qf on qf.query=q.query and qf.month=fm.m where fm.q>0 group by 1),
u as (select z.*, bs*kt*km*kq qa, case when bt<=0 and q90<=0 then coalesce(hp.per*power(qh.v,(P->>'season_pow')::numeric)*(P->>'hist_mult')::numeric,0) else rate*days*sk*plan_decay(m,p_asof,P) end qb,
   case when bt<=0 then 0 when q90<=0 then 1 when bs<=0 then 0 else (P->>'w_formula')::numeric end wf
   from z left join hp on hp.nm_id=z.nm_id left join qf qh on qh.query=z.query and qh.month=(z.m-interval '1 year')::date)
select u.nm_id,u.m, case when bt>0 then 'ly' when q90>0 then 'run' when fd is not null then 'hist' else 'new' end, base_raw, bs, ka, own, prior, r, kt, km, kq, sk, rate, qa, qb, wf,
  wf*qa+(1-wf)*qb, q30,q60,q90,l30,l60,l90,fd,bt,query,my,qy from u;
end $f$;
revoke execute on function plan_model(uuid,date,date,date,jsonb) from public, anon, authenticated;
revoke execute on function plan_decay(date,date,jsonb) from public, anon, authenticated;
update plan_algo set active=false where version<>'1.1';
insert into plan_algo(version,prm,active,note) values('1.1','{"n0_cab":100,"n0_sub":60,"n0_nm":30,"avail_cap":1.5,"season_pow":0.5,"season_cap":2.5,"query_pow":0.5,"market_pow":0.5,"trend_cap":2,"w_formula":0.4,"hist_mult":1,"w14":0.7,"decay":0.8}',true,'настроено на проверке апреля–ноября 2026 по трём кабинетам') on conflict (version) do update set prm=excluded.prm, active=true, note=excluded.note;
