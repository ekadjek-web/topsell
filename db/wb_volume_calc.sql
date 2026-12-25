-- Запасной объём: товара нет в отчёте о хранении, но WB его возил. Литры восстанавливаем из суммы доставки до клиента:
-- доставка = (46 + 14 × (литры − 1)) ₽ × коэффициент склада × курс. Проверка 25.12.2026: совпало у 390 из 406 артикулов.
-- Если тариф WB изменится, расчёт разойдётся с известными объёмами, и функция ничего не запишет.
alter table public.wb_nm_facts add column if not exists volume_calc numeric;
create or replace function public.wb_volume_calc() returns text language plpgsql security definer set search_path = public as $f$
declare ok numeric; n int; fx numeric;
begin
  select x.r into fx from (select (rub_kgs(id)->>'rate')::numeric r from cabinets where is_active) x where x.r > 0 limit 1;   -- курс у кабинетов отличается меньше чем на 1 %, а rub_kgs медленная: берём один
  if not coalesce(fx > 0, false) then return 'нет курса'; end if;
  create temp table t_vol on commit drop as
    select f.cabinet_id, f.nm_id, round((percentile_cont(0.5) within group (order by ((f.delivery / ((f.raw->>'dlvPrc')::numeric * fx)) - 46) / 14 + 1))::numeric, 2) v
    from fin_report_rows f
    where f.r_dlv = 1 and f.delivery > 0 and f.period_from >= current_date - 60 and f.raw->>'bonusTypeName' like 'К клиенту%' and (f.raw->>'dlvPrc')::numeric > 0
    group by 1, 2;
  analyze t_vol;
  select avg((abs(t.v - w.volume) <= greatest(0.25, 0.05 * w.volume))::int) into ok from t_vol t join wb_nm_facts w using (cabinet_id, nm_id) where w.volume > 1;
  if coalesce(ok, 0) < 0.8 then return 'формула не сходится: ' || coalesce(round(ok, 2)::text, 'нет данных'); end if;
  insert into wb_nm_facts (cabinet_id, nm_id, volume_calc) select t.cabinet_id, t.nm_id, t.v from t_vol t left join wb_nm_facts w using (cabinet_id, nm_id) where w.volume is null and t.v between 1.1 and 60
    on conflict (cabinet_id, nm_id) do update set volume_calc = excluded.volume_calc;
  get diagnostics n = row_count;
  return 'записано ' || n || ', сошлось ' || round(ok, 2);
end $f$;
revoke execute on function public.wb_volume_calc() from public, anon, authenticated;

do $$
declare f text; d text; a text := '(select v.volume from wb_nm_facts v where v.cabinet_id = dims_check.cabinet_id and v.nm_id = dims_check.nm_id) w_volume';
begin
  foreach f in array array['app_data', 'app_cab_data'] loop
    select pg_get_functiondef(oid) into d from pg_proc where proname = f and pronamespace = 'public'::regnamespace;
    if position('w_calc' in d) = 0 then
      if position(a in d) = 0 then raise exception 'нет места для w_calc в %', f; end if;
      execute replace(d, a, a || ', ' || replace(replace(a, 'v.volume', 'v.volume_calc'), 'w_volume', 'w_calc'));
    end if;
  end loop;
end $$;
select cron.schedule('topsell-wb-volume-calc', '50 4 * * *', 'select wb_volume_calc()');
