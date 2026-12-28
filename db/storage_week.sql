-- Хранение по артикулам и размерам за неделю. В финотчёте WB хранение идёт одной суммой на кабинет, поэтому
-- доли товаров берём из отчёта WB о платном хранении, а сумму — из финотчёта (итог всегда сходится с ним).
-- Загружает edge-функция wb-storage-week: по одной неделе одного кабинета за вызов, пока не заполнит все недели финотчётов.
create table if not exists public.wb_storage_week (
  cabinet_id uuid not null references cabinets(id) on delete cascade, wk date not null, nm_id bigint not null, ts text not null default '0',
  amount numeric not null, primary key (cabinet_id, wk, nm_id, ts));
alter table public.wb_storage_week enable row level security;
revoke all on public.wb_storage_week from anon, authenticated;

create or replace view public.storage_week_share with (security_invoker = true) as
select s.cabinet_id, s.wk, s.nm_id, s.ts, f.storage * s.amount / nullif(sum(s.amount) over (partition by s.cabinet_id, s.wk), 0) as st
from public.wb_storage_week s join public.fin_week f on f.cabinet_id = s.cabinet_id and f.wk = s.wk;
revoke all on public.storage_week_share from anon, authenticated;

-- поле st: null — отчёт о хранении за неделю ещё не загружен, 0 — товар на складе не лежал
do $$
declare d text;
begin
  select pg_get_functiondef('app_cab_data(uuid)'::regprocedure) into d;
  if position('storage_week_share' in d) = 0 then
    if position('round(other_wb) ow, round(ads) ads' in d) = 0 then raise exception 'нет места для st в app_cab_data'; end if;
    execute replace(d, 'round(other_wb) ow, round(ads) ads', 'round(other_wb) ow, (select case when exists (select 1 from wb_storage_week z where z.cabinet_id = p_cab and z.wk = product_weekly.period_from) then coalesce((select round(sum(v.st)) from storage_week_share v where v.cabinet_id = p_cab and v.wk = product_weekly.period_from and v.nm_id = product_weekly.nm_id), 0) end) st, round(ads) ads');
  end if;
  select pg_get_functiondef('app_product_sizes(uuid,date,date)'::regprocedure) into d;
  if position('storage_week_share' in d) = 0 then
    if position('''lc'', round(lc), ''ads''' in d) = 0 then raise exception 'нет места для st в app_product_sizes'; end if;
    execute replace(d, '''lc'', round(lc), ''ads''', '''lc'', round(lc), ''lg'', round(lg), ''st'', case when exists (select 1 from wb_storage_week z where z.cabinet_id = p_cab and z.wk = x.wk) then coalesce((select round(sum(v.st)) from storage_week_share v where v.cabinet_id = p_cab and v.wk = x.wk and v.nm_id = x.nm_id and v.ts = x.ts), 0) end, ''ads''');
  end if;
end $$;

select cron.schedule('topsell-wb-storage-week', '2-59/3 5-23 * * *', $c$select net.http_post(url := 'https://ureaipxdeyocfjckstfb.supabase.co/functions/v1/wb-storage-week', headers := jsonb_build_object('x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret'), 'content-type', 'application/json'), body := '{}'::jsonb, timeout_milliseconds := 140000)$c$);
