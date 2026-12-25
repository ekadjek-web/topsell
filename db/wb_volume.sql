-- Объём товара по данным WB (номенклатура кабинета): по нему WB считает логистику и хранение.
-- Загружает edge-функция wb-volume из отчёта о платном хранении, раз в день по каждому кабинету.
alter table public.wb_nm_facts add column if not exists volume numeric, add column if not exists volume_day date;

-- поле w_volume в наборе dims обеих функций сайта
do $$
declare f text; d text;
begin
  foreach f in array array['app_data', 'app_cab_data'] loop
    select pg_get_functiondef(oid) into d from pg_proc where proname = f and pronamespace = 'public'::regnamespace;
    if position('w_volume' in d) = 0 then
      if position('last_penalty, fines from dims_check' in d) = 0 then raise exception 'нет места для w_volume в %', f; end if;
      execute replace(d, 'last_penalty, fines from dims_check', 'last_penalty, fines, (select v.volume from wb_nm_facts v where v.cabinet_id = dims_check.cabinet_id and v.nm_id = dims_check.nm_id) w_volume from dims_check');
    end if;
  end loop;
end $$;

select cron.schedule('topsell-wb-volume', '1-59/3 4 * * *', $c$select net.http_post(url := 'https://ureaipxdeyocfjckstfb.supabase.co/functions/v1/wb-volume', headers := jsonb_build_object('x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret'), 'content-type', 'application/json'), body := '{}'::jsonb, timeout_milliseconds := 140000)$c$);
