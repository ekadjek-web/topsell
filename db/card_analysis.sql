-- TOPSELL · «Товары → Анализ карточки». Запустить один раз: Supabase → SQL Editor → вставить весь файл → Run. Повторный запуск безопасен.
-- Что делает: 1) создаёт 3 новые таблицы (wb_funnel, wb_funnel_days, wb_funnel_req); 2) раз в минуту проверяет, каких дней не хватает, и берёт их из WB
-- (только чтение, вашими токенами): 75 дней истории загрузятся примерно за час, дальше — несколько запросов в день; 3) добавляет функции чтения для сайта.
-- Что удаляет: строки wb_funnel старше 80 дней и собственные уже обработанные ответы WB. Существующие таблицы и данные не меняет.
begin;
-- «Товары → Анализ карточки»: воронка карточки по дням из WB (переходы → корзина → заказ) и данные для поиска причины спада.
-- Сбор: POST /api/analytics/v3/sales-funnel/products, один запрос на кабинет в минуту (лимит WB 3/мин), ответ содержит сразу два дня: d и d-1.
create table if not exists wb_funnel (
  cabinet_id uuid not null references cabinets(id) on delete cascade, nm_id bigint not null, day date not null,
  opens int not null, carts int not null, orders int not null, buyouts int not null, cancels int not null, wish int not null,
  ready_h smallint, loc smallint, stock int,          -- срок доставки в часах, % локальных заказов; остаток — только на момент загрузки «вчера»
  primary key (cabinet_id, nm_id, day));
create table if not exists wb_funnel_days (cabinet_id uuid not null references cabinets(id) on delete cascade, day date not null, loaded_at timestamptz not null, primary key (cabinet_id, day));
create table if not exists wb_funnel_req (req_id bigint primary key, cabinet_id uuid not null references cabinets(id) on delete cascade, d date not null, at timestamptz not null default now());
alter table wb_funnel enable row level security;
alter table wb_funnel_days enable row level security;
alter table wb_funnel_req enable row level security;
revoke all on wb_funnel, wb_funnel_days, wb_funnel_req from anon, authenticated;

create or replace function wb_funnel_tick() returns text language plpgsql security definer set search_path to 'public' as $$
declare q record; c record; j jsonb; t text; rid bigint; v_d date; v_today date := (now() at time zone 'Europe/Moscow')::date; got int := 0; sent int := 0; k int; lid bigint;
begin
  for q in select r.req_id, r.cabinet_id, r.d, r.at, h.id hid, h.status_code, h.content, h.error_msg from wb_funnel_req r left join net._http_response h on h.id = r.req_id loop
    if q.hid is null then
      if q.at < now() - interval '4 minutes' then delete from wb_funnel_req where req_id = q.req_id; end if;
      continue;
    end if;
    j := null;
    if q.status_code = 200 then begin j := q.content::jsonb->'data'->'products'; exception when others then j := null; end; end if;
    if jsonb_typeof(j) = 'array' then
      insert into wb_funnel as f (cabinet_id, nm_id, day, opens, carts, orders, buyouts, cancels, wish, ready_h, loc, stock)
      select q.cabinet_id, (p->'product'->>'nmId')::bigint, (s->'period'->>'start')::date, (s->>'openCount')::int, (s->>'cartCount')::int, (s->>'orderCount')::int, (s->>'buyoutCount')::int, (s->>'cancelCount')::int, coalesce((s->>'addToWishlist')::int, 0),
        nullif(coalesce((s->'timeToReady'->>'days')::int, 0) * 24 + coalesce((s->'timeToReady'->>'hours')::int, 0), 0), (s->>'localizationPercent')::numeric::int,
        case when (s->'period'->>'start')::date = v_today - 1 then (p->'product'->'stocks'->>'wb')::int end
      from jsonb_array_elements(j) p cross join lateral (values (p->'statistic'->'selected'), (p->'statistic'->'past')) x(s)
      where s is not null and (s->'period'->>'start') = (s->'period'->>'end') and (s->'period'->>'start')::date in (q.d, q.d - 1)
        and ((s->>'openCount')::int > 0 or (s->>'orderCount')::int > 0)
      on conflict (cabinet_id, nm_id, day) do update set opens = excluded.opens, carts = excluded.carts, orders = excluded.orders, buyouts = excluded.buyouts, cancels = excluded.cancels,
        wish = excluded.wish, ready_h = excluded.ready_h, loc = excluded.loc, stock = coalesce(excluded.stock, f.stock);
      get diagnostics k = row_count; got := got + k;
      insert into wb_funnel_days values (q.cabinet_id, q.d, now()), (q.cabinet_id, q.d - 1, now()) on conflict (cabinet_id, day) do update set loaded_at = now();
      insert into sync_log (cabinet_id, source, finished_at, status, rows_loaded) values (q.cabinet_id, 'funnel', now(), 'ok', k);
    else
      insert into sync_log (cabinet_id, source, finished_at, status, error) values (q.cabinet_id, 'funnel', now(), 'error', left(coalesce(q.status_code::text, '') || ' ' || coalesce(q.error_msg, q.content, ''), 300));
    end if;
    delete from wb_funnel_req where req_id = q.req_id;
    delete from net._http_response where id = q.req_id;
  end loop;
  for c in select id from cabinets where is_active and id not in (select cabinet_id from wb_funnel_req) loop
    -- после ошибки ждём 10 минут
    if exists (select 1 from sync_log where cabinet_id = c.id and source = 'funnel' and status = 'error' and started_at > now() - interval '10 minutes') then continue; end if;
    -- нет дня → загрузить; последние 3 дня обновляем раз в 6 часов, 30 дней — раз в 4 дня (доходят выкупы)
    select g::date into v_d from generate_series(v_today - 75, v_today - 1, interval '1 day') g left join wb_funnel_days w on w.cabinet_id = c.id and w.day = g::date
      where w.day is null or (g::date >= v_today - 3 and w.loaded_at < now() - interval '6 hours') or (g::date >= v_today - 30 and w.loaded_at < now() - interval '4 days')
      order by g desc limit 1;
    if v_d is null then continue; end if;
    t := get_wb_token(c.id); if t is null then continue; end if;
    select net.http_post(url := 'https://seller-analytics-api.wildberries.ru/api/analytics/v3/sales-funnel/products', headers := jsonb_build_object('Authorization', t, 'Content-Type', 'application/json'),
      body := jsonb_build_object('selectedPeriod', jsonb_build_object('start', v_d::text, 'end', v_d::text), 'pastPeriod', jsonb_build_object('start', (v_d - 1)::text, 'end', (v_d - 1)::text), 'nmIds', '[]'::jsonb, 'limit', 1000, 'offset', 0), timeout_milliseconds := 60000) into rid;
    insert into wb_funnel_req (req_id, cabinet_id, d) values (rid, c.id, v_d); sent := sent + 1;
  end loop;
  delete from wb_funnel where day < v_today - 80;
  return format('записано %s, запросов %s', got, sent);
end $$;

-- данные одной карточки по дням (последние 75 полных дней). Выводы считает сайт.
create or replace function app_card_analysis(p_cab uuid, p_nm bigint) returns json language sql stable security definer set search_path to 'public' as $$
with t as (select (now() at time zone 'Europe/Moscow')::date d1), b as (select d1 - 75 d0, d1 - 1 d9 from t),
s as (select subject from products where cabinet_id = p_cab and nm_id = p_nm)
select json_build_object('nm', p_nm, 'd0', (select d0 from b), 'd9', (select d9 from b),
 'days', (select coalesce(json_agg(day order by day), '[]') from wb_funnel_days, b where cabinet_id = p_cab and day between d0 and d9),
 'fn', (select coalesce(json_agg(json_build_array(day, opens, carts, orders, buyouts, cancels, wish, ready_h, loc, stock) order by day), '[]') from wb_funnel, b where cabinet_id = p_cab and nm_id = p_nm and day between d0 and d9),
 'cat', (select coalesce(json_agg(json_build_array(day, o, c, r, n) order by day), '[]') from (select f.day, sum(opens) o, sum(carts) c, sum(orders) r, count(*) n from wb_funnel f join products p on p.cabinet_id = f.cabinet_id and p.nm_id = f.nm_id, b where f.cabinet_id = p_cab and f.nm_id <> p_nm and p.subject = (select subject from s) and f.day between d0 and d9 group by 1) x),
 'subject', (select subject from s),
 'pr', (select coalesce(json_agg(json_build_array(d, n, p, f, spp) order by d), '[]') from (select (order_dt at time zone 'Europe/Moscow')::date d, count(*) n, round(avg(price_with_disc)) p, round(avg(finished_price)) f, round(avg(spp), 1) spp from orders where cabinet_id = p_cab and nm_id = p_nm and order_dt > now() - interval '78 days' group by 1) x, b where d between d0 and d9),
 'sz', (select coalesce(json_agg(json_build_array(ts, d, n)), '[]') from (select coalesce(ps.tech_size, o.tech_size) ts, (order_dt at time zone 'Europe/Moscow')::date d, count(*) n from orders o left join product_sizes ps on ps.cabinet_id = o.cabinet_id and ps.barcode = o.barcode where o.cabinet_id = p_cab and o.nm_id = p_nm and order_dt > now() - interval '78 days' group by 1, 2) x),
 'sl', (select coalesce(json_agg(json_build_array(d, q, r) order by d), '[]') from (select (sale_dt at time zone 'Europe/Moscow')::date d, count(*) filter (where not is_return) q, count(*) filter (where is_return) r from sales where cabinet_id = p_cab and nm_id = p_nm and sale_dt > now() - interval '78 days' group by 1) x),
 'ad0', (select min(stat_date) from ad_stats where cabinet_id = p_cab),
 'ad', (select coalesce(json_agg(json_build_array(stat_date, v, c, a, o, s, n) order by stat_date), '[]') from (select stat_date, sum(views) v, sum(clicks) c, sum(atbs) a, sum(orders) o, round(sum(sum)) s, count(distinct advert_id) filter (where views > 0) n from ad_stats, b where cabinet_id = p_cab and nm_id = p_nm and conversion_type = 'direct' and stat_date between d0 and d9 group by 1) x),
 'pos', (select coalesce(json_agg(json_build_array(day, v, p) order by day), '[]') from (select day, sum(views) v, round(sum(avg_pos * views) / nullif(sum(views), 0), 1) p from wb_ad_clusters where cabinet_id = p_cab and nm_id = p_nm and avg_pos > 0 and views > 0 and day >= current_date - 40 group by 1) x),
 'fb', (select coalesce(json_agg(json_build_array(d, n, s, neg) order by d), '[]') from (select (created_at at time zone 'Europe/Moscow')::date d, count(*) n, sum(rating) s, count(*) filter (where rating <= 3) neg from wb_feedbacks where cabinet_id = p_cab and nm_id = p_nm and created_at > now() - interval '78 days' group by 1) x),
 'fball', (select json_build_array(count(*), round(avg(rating), 2)) from wb_feedbacks where cabinet_id = p_cab and nm_id = p_nm),
 'season', (select coalesce(json_agg(json_build_array(wk, freq, query) order by wk), '[]') from market_season m, b where m.subject = (select subject from s) and wk >= d0 - 7),
 'price', (select json_build_object('p', price, 'dp', disc_price, 'disc', discount, 'spp', spp, 'cur', currency) from wb_prices where cabinet_id = p_cab and nm_id = p_nm))
$$;

-- список карточек кабинета: заказы и переходы за последние 14 полных дней и за 14 дней до них
create or replace function app_card_list(p_cab uuid) returns json language sql stable security definer set search_path to 'public' as $$
with b as (select (now() at time zone 'Europe/Moscow')::date d1),
f as (select nm_id, coalesce(sum(orders) filter (where day >= d1 - 14), 0) o1, coalesce(sum(orders) filter (where day < d1 - 14), 0) o0, coalesce(sum(opens) filter (where day >= d1 - 14), 0) c1, coalesce(sum(opens) filter (where day < d1 - 14), 0) c0 from wb_funnel, b where cabinet_id = p_cab and day between d1 - 28 and d1 - 1 group by 1)
select json_build_object('ready', (select count(*) from wb_funnel_days, b where cabinet_id = p_cab and day between d1 - 28 and d1 - 1), 'total', (select count(*) from wb_funnel_days where cabinet_id = p_cab),
 'rows', (select coalesce(json_agg(json_build_array(nm_id, o1, o0, c1, c0)), '[]') from f))
$$;

-- вход для сайта по коду-приглашению: раздел «Товары» и только свои кабинеты
create or replace function card_remote(p_code text, p_action text, p_args jsonb) returns json language plpgsql security definer set search_path to 'public' as $$
declare m jsonb := team_auth(p_code)::jsonb; s jsonb; c text := p_args->>'cab';
begin
  if m is null then raise exception 'Код не найден или доступ отключён'; end if; s := m->'perms'->'s';
  if m->>'role' <> 'owner' and jsonb_typeof(s) = 'array' and not s ? 'goods' then raise exception 'Этот раздел вам не открыт'; end if;
  if c is null or not exists (select 1 from jsonb_array_elements_text(m->'cabinets') t where t = c) then raise exception 'Нет доступа к этому кабинету'; end if;
  if p_action = 'card_list' then return app_card_list(c::uuid); end if;
  if p_action = 'card_analysis' then return app_card_analysis(c::uuid, (p_args->>'nm')::bigint); end if;
  raise exception 'unknown action';
end $$;
revoke all on function wb_funnel_tick(), app_card_analysis(uuid, bigint), app_card_list(uuid), card_remote(text, text, jsonb) from public, anon, authenticated;

select cron.schedule('topsell-wb-funnel', '* * * * *', 'select wb_funnel_tick()');
commit;
select 'Готово: сбор воронки карточек включён' as itog;
