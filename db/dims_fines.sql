-- Колонки cnt / total / windows заполняет функция wb-measure: одна строка на замер и день, внутри все штрафы этого дня.
alter table public.dimension_penalties add column if not exists cnt int, add column if not exists total numeric, add column if not exists windows jsonb;

-- Штрафы за заниженные габариты: сколько заказов попало в период занижения, сколько выкуплено, сколько штрафов ещё ждать.
-- Правило WB, проверенное по финотчётам: штраф приходит в день выкупа за каждый заказ, оформленный (по Москве) в период занижения.
-- Изредка он приходит и за отказ покупателя после доставки (оферта, п. 13.3.7.1): такие заказы считаются отменёнными, rf — сколько их.
-- Фактические суммы — из финотчёта (сомы); ожидаемые (ns, ws, we) — тариф штрафа из отчёта замеров, в рублях; сайт переводит их в сомы по курсу fx.
create index if not exists fin_report_rows_penalty_idx on public.fin_report_rows (cabinet_id) where penalty <> 0;

create or replace view public.dims_fines with (security_invoker = true) as
with w as (
  select d.cabinet_id, d.nm_id, (x->>'a')::date a, (x->>'b')::date b, max((x->>'amt')::numeric) amt
  from dimension_penalties d
  cross join lateral jsonb_array_elements(coalesce(case when jsonb_typeof(d.windows) = 'string' then (d.windows #>> '{}')::jsonb else d.windows end, jsonb_build_array(jsonb_build_object('a', d.date_start::date, 'b', d.date_end::date, 'amt', d.penalty_amount)))) x
  where d.date_end > now() - interval '120 days' and nullif(x->>'a', '') is not null and nullif(x->>'b', '') is not null
  group by 1, 2, 3, 4
), f as (
  select cabinet_id, raw->>'srid' srid, max(nm_id) nm_id, sum(penalty) p from fin_report_rows
  where penalty <> 0 and raw->>'bonusTypeName' ilike 'Занижение%габарит%' group by 1, 2
), mm as materialized (   -- до какого дня загружены финотчёты
  select c.id cabinet_id, (select r.period_to from fin_report_rows r where r.cabinet_id = c.id order by r.period_from desc limit 1) mx from cabinets c
), o as (   -- один заказ — один период
  select distinct on (o.cabinet_id, o.srid) o.cabinet_id, o.nm_id, o.srid, o.is_cancel, (o.order_dt at time zone 'Europe/Moscow')::date od, w.a, w.b, w.amt
  from w join orders o on o.cabinet_id = w.cabinet_id and o.nm_id = w.nm_id and (o.order_dt at time zone 'Europe/Moscow')::date between w.a and w.b
  order by o.cabinet_id, o.srid, w.a desc
), s as (
  select cabinet_id, srid, min((sale_dt at time zone 'Europe/Moscow')::date) sd from sales where not is_return group by 1, 2
), j as (
  select o.*, f.p, case when f.p is not null and s.sd is null and o.is_cancel then 'rf' when f.p is not null then 'fined' when s.sd > mm.mx then 'new' when s.sd is not null then 'free' when o.is_cancel then 'canc'
    when o.od < current_date - 30 then 'lost' else 'wait' end st
  from o join mm on mm.cabinet_id = o.cabinet_id left join s on s.cabinet_id = o.cabinet_id and s.srid = o.srid left join f on f.cabinet_id = o.cabinet_id and f.srid = o.srid
), g as (
  select cabinet_id, nm_id, min(a) a, max(b) b, count(*) ord, count(*) filter (where st in ('fined', 'new', 'free')) buy, count(*) filter (where st in ('canc', 'lost', 'rf')) canc,
    count(*) filter (where st in ('fined', 'rf')) fq, round(sum(p), 2) fs, count(*) filter (where st = 'new') nq, coalesce(sum(amt) filter (where st = 'new'), 0) ns,
    count(*) filter (where st = 'wait') wait, coalesce(sum(amt) filter (where st = 'wait'), 0) ws, count(*) filter (where st = 'rf') rf
  from j group by 1, 2
)
select cabinet_id, nm_id, a, b, ord, buy, canc, fq, fs, nq, ns, wait, ws, round(ws * (buy + rf) / nullif(buy + canc, 0), 2) we, rf from g;

-- Когда габариты в карточке исправили: замер WB был больше карточки более чем на 10 % (и больше 2 л — оферта, п. 13.3.6), теперь нет.
alter table public.products add column if not exists dims_fixed_at timestamptz;
create or replace function public.mark_dims_fixed() returns trigger language plpgsql set search_path = public as $$
declare v numeric; o numeric := old.dim_length * old.dim_width * old.dim_height / 1000.0; n numeric := new.dim_length * new.dim_width * new.dim_height / 1000.0;
begin
  select volume into v from wb_measurements where cabinet_id = new.cabinet_id and nm_id = new.nm_id order by dt desc limit 1;
  if v > 2 and o < v / 1.1 and n >= v / 1.1 then new.dims_fixed_at := now(); end if;
  return new;
end $$;
drop trigger if exists products_dims_fixed on public.products;
create trigger products_dims_fixed before update of dim_length, dim_width, dim_height on public.products for each row
  when ((old.dim_length, old.dim_width, old.dim_height) is distinct from (new.dim_length, new.dim_width, new.dim_height)) execute function public.mark_dims_fixed();

create or replace view public.dims_check with (security_invoker = true) as
with m as (
  select distinct on (cabinet_id, nm_id) cabinet_id, nm_id, dt, length, width, height, volume, photo_urls from wb_measurements order by cabinet_id, nm_id, dt desc
), fr as (select cabinet_id, min(period_from) mn from fin_report_rows group by 1
), pf as (   -- штрафы из финотчётов, сомы
  select cabinet_id, nm_id, sum(penalty) p from fin_report_rows where penalty <> 0 and raw->>'bonusTypeName' ilike 'Занижение%габарит%' group by 1, 2
), pen as (  -- до начала загруженных финотчётов — из отчёта замеров, рубли (fines.old), сайт переводит в сомы
  select d.cabinet_id, d.nm_id, sum(coalesce(d.total, d.penalty_amount - coalesce(d.reversal_amount, 0))) filter (where d.dt_bonus::date < fr.mn or fr.mn is null) p, max(d.dt_bonus) last_penalty
  from dimension_penalties d left join fr on fr.cabinet_id = d.cabinet_id group by 1, 2
)
select p.cabinet_id, p.nm_id, p.vendor_code, p.title, p.subject, p.dim_length, p.dim_width, p.dim_height, p.dim_weight, p.dim_valid,
  round(p.dim_length * p.dim_width * p.dim_height / 1000.0, 3) as card_volume, m.dt as measured_at, m.length as m_length, m.width as m_width, m.height as m_height, m.volume as m_volume, m.photo_urls as m_photos,
  case when m.volume is null or p.dim_length is null then null::numeric else round((p.dim_length * p.dim_width * p.dim_height / 1000.0 - m.volume) / nullif(m.volume, 0) * 100, 1) end as diff_pct,
  pf.p as penalty, pen.last_penalty,
  case when df.nm_id is null and pen.p is null and p.dims_fixed_at is null then null else jsonb_build_object('fx', p.dims_fixed_at::date, 'old', pen.p, 'a', df.a, 'b', df.b, 'ord', df.ord, 'buy', df.buy, 'canc', df.canc, 'fq', df.fq, 'fs', df.fs, 'nq', df.nq, 'ns', df.ns, 'wait', df.wait, 'ws', df.ws, 'we', df.we, 'rf', df.rf) end as fines
from products p
  left join m on m.cabinet_id = p.cabinet_id and m.nm_id = p.nm_id
  left join pen on pen.cabinet_id = p.cabinet_id and pen.nm_id = p.nm_id
  left join pf on pf.cabinet_id = p.cabinet_id and pf.nm_id = p.nm_id
  left join dims_fines df on df.cabinet_id = p.cabinet_id and df.nm_id = p.nm_id;

-- поле fines в наборе dims обеих функций сайта
do $$
declare f text; d text;
begin
  foreach f in array array['app_data', 'app_cab_data'] loop
    select pg_get_functiondef(oid) into d from pg_proc where proname = f and pronamespace = 'public'::regnamespace;
    if position('last_penalty, fines from dims_check' in d) = 0 then
      execute replace(d, 'last_penalty from dims_check', 'last_penalty, fines from dims_check');
    end if;
  end loop;
end $$;
