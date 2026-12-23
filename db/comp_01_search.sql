-- Анализ конкурентов · этап 2 «Поиск»: тип и подтверждение конкурента, источники поиска, журнал пересчитанных дней, действия раздела.
-- Ничего не удаляет: только новые колонки, одна новая таблица и замена функций. Оценки Wildbox хранятся отдельно от фактов кабинета.

-- 1. Таблицы
alter table comp_watch
  add column if not exists kind text check (kind in ('direct','indirect','leader')),
  add column if not exists status text not null default 'confirmed' check (status in ('candidate','confirmed','excluded')),
  add column if not exists decided_by text,
  add column if not exists decided_at timestamptz;
update comp_watch set status = case when not active then 'excluded' when auto then 'candidate' else 'confirmed' end where decided_at is null;
-- один конкурент может относиться к нескольким нашим артикулам
alter table comp_watch drop constraint if exists comp_watch_cabinet_id_comp_nm_key;
alter table comp_watch drop constraint if exists comp_watch_pair_key;
alter table comp_watch add constraint comp_watch_pair_key unique nulls not distinct (cabinet_id, own_nm, comp_nm);

alter table comp_suggest
  add column if not exists seller text,
  add column if not exists subject text,
  add column if not exists reviews numeric,
  add column if not exists via text[] not null default '{}',
  add column if not exists pos int,
  add column if not exists is_ad boolean,
  add column if not exists rejected_at timestamptz,
  add column if not exists rejected_by text;
update comp_suggest set via = array[rel] where via = '{}' and rel is not null;

alter table comp_req
  add column if not exists kind text not null default 'article' check (kind in ('article','query','category')),
  add column if not exists q text,
  add column if not exists price_from numeric,
  add column if not exists price_to numeric,
  add column if not exists requested_by text,
  add column if not exists tries int not null default 0,
  add column if not exists found int,
  add column if not exists error text;
alter table comp_req drop constraint if exists comp_req_pkey;
alter table comp_req add constraint comp_req_pkey primary key (cabinet_id, own_nm, kind);

alter table comp_daily
  add column if not exists old_price numeric,
  add column if not exists source text not null default 'wildbox',
  add column if not exists reliability text not null default 'estimate';
create table if not exists comp_daily_rev (
  id bigint generated always as identity primary key, nm bigint not null, d date not null,
  price numeric, old_price numeric, discount numeric, qty numeric, orders numeric, proceeds numeric, rating numeric, reviews numeric,
  source text, fetched_at timestamptz, replaced_at timestamptz not null default now());
create index if not exists comp_daily_rev_nm on comp_daily_rev (nm, d);
alter table comp_daily_rev enable row level security;
revoke all on comp_daily_rev from anon, authenticated;

create or replace function comp_daily_keep() returns trigger language plpgsql security definer set search_path = public as $f$
begin
  if (old.price, old.old_price, old.discount, old.qty, old.orders, old.proceeds, old.rating, old.reviews)
     is distinct from (new.price, new.old_price, new.discount, new.qty, new.orders, new.proceeds, new.rating, new.reviews) then
    insert into comp_daily_rev (nm, d, price, old_price, discount, qty, orders, proceeds, rating, reviews, source, fetched_at)
    values (old.nm, old.d, old.price, old.old_price, old.discount, old.qty, old.orders, old.proceeds, old.rating, old.reviews, old.source, old.updated_at);
  end if;
  return new;
end $f$;
drop trigger if exists comp_daily_keep on comp_daily;
create trigger comp_daily_keep before update on comp_daily for each row execute function comp_daily_keep();

-- 2. Прежние функции под новую уникальность (их ещё вызывают открытые страницы сайта)
create or replace function comp_add(p_cab uuid, p_comp bigint, p_own bigint, p_note text) returns json language plpgsql security definer set search_path = public as $f$
declare v uuid;
begin
  if p_own is not null and not exists (select 1 from comp_watch where cabinet_id = p_cab and own_nm = p_own and comp_nm = p_comp) then
    update comp_watch set own_nm = p_own where cabinet_id = p_cab and own_nm is null and comp_nm = p_comp;
  end if;
  insert into comp_watch (cabinet_id, comp_nm, own_nm, note, active, status) values (p_cab, p_comp, p_own, nullif(p_note, ''), true, 'confirmed')
  on conflict on constraint comp_watch_pair_key do update set note = coalesce(excluded.note, comp_watch.note), active = true, status = 'confirmed'
  returning id into v;
  return json_build_object('ok', true, 'id', v);
end $f$;
create or replace function comp_off(p_cab uuid, p_comp bigint) returns json language sql security definer set search_path = public as $f$
  update comp_watch set active = false, status = 'excluded' where cabinet_id = p_cab and comp_nm = p_comp;
  select json_build_object('ok', true);
$f$;
create or replace function comp_request(p_cab uuid, p_own bigint) returns json language sql security definer set search_path = public as $f$
  insert into comp_req (cabinet_id, own_nm, kind, requested_at) values (p_cab, p_own, 'article', now())
  on conflict (cabinet_id, own_nm, kind) do update set requested_at = now(), done_at = null, tries = 0, error = null
  returning json_build_object('ok', true);
$f$;
create or replace function comp_own_save(p_cab uuid, p_nms bigint[]) returns json language plpgsql security definer set search_path = public as $f$
declare n_new int; n_off int;
begin
  with ins as (insert into comp_own (cabinet_id, nm_id, active) select p_cab, x, true from unnest(p_nms) x
    on conflict (cabinet_id, nm_id) do update set active = true where comp_own.active = false returning nm_id)
  select count(*) into n_new from ins;
  insert into comp_req (cabinet_id, own_nm, kind, requested_at) select p_cab, x, 'article', now() from unnest(p_nms) x
  on conflict (cabinet_id, own_nm, kind) do nothing;
  with off as (update comp_own set active = false where cabinet_id = p_cab and active and nm_id <> all(p_nms) returning nm_id)
  select count(*) into n_off from off;
  update comp_watch set active = false where cabinet_id = p_cab and active and own_nm in (select nm_id from comp_own where cabinet_id = p_cab and not active);
  return json_build_object('ok', true, 'added', n_new, 'removed', n_off);
end $f$;
-- автозакрепление выключено: полное совпадение фото и характеристик теперь только предлагает тип, решение за менеджером
create or replace function comp_auto_pin() returns integer language sql security definer set search_path = public as $f$ select 0 $f$;

-- 3. Предложение типа: правило и причина видны менеджеру
create or replace function comp_kind_guess(p_own_subject text, p_own_price numeric, p_subject text, p_price numeric, p_phd int, p_via text[], p_attr jsonb) returns jsonb language plpgsql immutable set search_path = public as $f$
declare n int; k int; r numeric := case when p_own_price > 0 and p_price > 0 then p_price / p_own_price end; near boolean; pt text;
begin
  select count(*), count(*) filter (where (v->>'ok')::boolean) into n, k from jsonb_each(coalesce(p_attr, '{}')) e(x, v);
  near := r between 0.7 and 1.3;
  pt := case when r is null then 'цена неизвестна' when r >= 0.995 and r < 1.005 then 'цена как у вас' else 'цена ' || case when r < 1 then 'ниже' else 'выше' end || ' вашей на ' || abs(round((r - 1) * 100)) || '%' end;
  if p_phd <= 10 then return jsonb_build_object('k', 'direct', 'w', 'почти то же фото, ' || pt); end if;
  if p_subject is not null and p_own_subject is not null and p_subject <> p_own_subject and p_own_subject not ilike left(p_subject, greatest(length(p_subject) - 1, 4)) || '%' then
    return jsonb_build_object('k', 'indirect', 'w', 'другая категория: ' || p_subject); end if;
  if 'category' = any(p_via) then return jsonb_build_object('k', 'leader', 'w', 'в верхних строках категории по оценке выручки'); end if;
  if near and n >= 3 and k >= n * 0.6 then return jsonb_build_object('k', 'direct', 'w', 'совпало ' || k || ' из ' || n || ' характеристик, ' || pt); end if;
  if near and p_phd <= 18 then return jsonb_build_object('k', 'direct', 'w', 'похожее фото, ' || pt); end if;
  if near and 'query' = any(p_via) and p_subject is not null then return jsonb_build_object('k', 'direct', 'w', 'та же категория и тот же запрос, ' || pt); end if;
  if r is null then return jsonb_build_object('k', null, 'w', 'мало данных: нет цены'); end if;
  if near then return jsonb_build_object('k', 'indirect', 'w', 'WB считает похожим, но фото или характеристики не совпали; ' || pt); end if;
  return jsonb_build_object('k', 'indirect', 'w', 'другой ценовой уровень: ' || pt);
end $f$;

-- 4. Действия раздела. Права проверяются здесь: кабинет, раздел «Продажи», право менять
create or replace function comp_state(p_cab uuid, p_own bigint) returns jsonb language sql stable security definer set search_path = public as $f$
 with pr as (select p.nm_id, p.vendor_code vc, p.title, p.subject, w.disc_price price, q.query from products p
     left join wb_prices w on w.cabinet_id = p.cabinet_id and w.nm_id = p.nm_id left join plan_query q on q.cabinet_id = p.cabinet_id and q.nm_id = p.nm_id where p.cabinet_id = p_cab),
 own as (select o.nm_id, o.added_at from comp_own o where o.cabinet_id = p_cab and o.active),
 w as (select w.* from comp_watch w where w.cabinet_id = p_cab and (w.own_nm is null or w.own_nm in (select nm_id from own))),
 sg as (select s.* from comp_suggest s where s.cabinet_id = p_cab and s.own_nm in (select nm_id from own)),
 cand as (select s.own_nm, count(*) n from sg s where s.rejected_at is null and not exists (select 1 from w where w.own_nm = s.own_nm and w.comp_nm = s.nm) group by 1),
 dl as (select c.nm, max(c.d) d, sum(c.orders) o, sum(c.proceeds) p, count(*) n, max(c.updated_at) at,
     (array_agg(c.price order by c.d desc) filter (where c.price > 0))[1] price, (array_agg(c.qty order by c.d desc))[1] qty,
     (array_agg(c.rating order by c.d desc) filter (where c.rating is not null))[1] rating, (array_agg(c.reviews order by c.d desc) filter (where c.reviews is not null))[1] reviews
   from comp_daily c where c.nm in (select comp_nm from w) and c.d > (select max(d) - 30 from comp_daily x where x.nm = c.nm) group by 1)
 select jsonb_build_object(
  'goods', (select coalesce(jsonb_agg(jsonb_build_object('nm', nm_id, 'vc', vc, 't', title, 's', subject, 'price', price, 'q', query) order by vc), '[]') from pr),
  'own', (select coalesce(jsonb_agg(jsonb_build_object('nm', own.nm_id, 'at', own.added_at, 'cand', coalesce((select n from cand where own_nm = own.nm_id), 0) + (select count(*) from w where own_nm = own.nm_id and status = 'candidate'),
      'conf', (select count(*) from w where own_nm = own.nm_id and status = 'confirmed' and active), 'excl', (select count(*) from w where own_nm = own.nm_id and status = 'excluded') + (select count(*) from sg where sg.own_nm = own.nm_id and rejected_at is not null and not exists (select 1 from w where w.own_nm = sg.own_nm and w.comp_nm = sg.nm)),
      'req', (select coalesce(jsonb_agg(jsonb_build_object('k', r.kind, 'q', r.q, 'pf', r.price_from, 'pt', r.price_to, 'at', r.requested_at, 'done', r.done_at, 'found', r.found, 'err', r.error, 'tries', r.tries) order by r.kind), '[]') from comp_req r where r.cabinet_id = p_cab and r.own_nm = own.nm_id)) order by own.added_at), '[]') from own),
  'watch', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'nm', w.comp_nm, 'own', w.own_nm, 'st', w.status, 'on', w.active, 'k', w.kind, 'note', w.note, 'by', w.decided_by, 'at', coalesce(w.decided_at, w.added_at),
      'name', coalesce(m.name, s.name), 'brand', coalesce(m.brand, s.brand), 'seller', coalesce(m.seller, s.seller), 'subj', coalesce(m.subject, s.subject),
      'price', coalesce(dl.price, s.price), 'rating', coalesce(dl.rating, s.rating), 'reviews', coalesce(dl.reviews, s.reviews), 'qty', coalesce(dl.qty, s.qty), 'o30', coalesce(dl.o, s.orders30), 'p30', coalesce(dl.p, s.proceeds30),
      'days', dl.n, 'd', dl.d, 'got', coalesce(dl.at, s.updated_at), 'phd', s.phd, 'via', s.via,
      'g', case when w.kind is null and w.own_nm is not null then comp_kind_guess(o.subject, o.price, coalesce(m.subject, s.subject), coalesce(dl.price, s.price), s.phd, coalesce(s.via, '{}'), comp_attr_cmp(w.own_nm, w.comp_nm)) end) order by w.added_at), '[]')
     from w left join comp_meta m on m.nm = w.comp_nm left join dl on dl.nm = w.comp_nm left join sg s on s.own_nm = w.own_nm and s.nm = w.comp_nm left join pr o on o.nm_id = w.own_nm),
  'sugg', (select coalesce(jsonb_agg(jsonb_build_object('nm', s.nm, 'own', s.own_nm, 'name', coalesce(s.name, m.name), 'brand', coalesce(s.brand, m.brand), 'seller', coalesce(s.seller, m.seller), 'subj', coalesce(s.subject, m.subject), 'price', s.price, 'rating', s.rating, 'reviews', s.reviews, 'qty', s.qty,
      'o30', s.orders30, 'p30', s.proceeds30, 'got', s.updated_at, 'phd', s.phd, 'via', s.via, 'pos', s.pos, 'ad', s.is_ad, 'rej', s.rejected_at, 'rejby', s.rejected_by, 'am', nullif(a.am, '{}'),
      'g', comp_kind_guess(o.subject, o.price, coalesce(s.subject, m.subject), s.price, s.phd, s.via, a.am)) order by s.proceeds30 desc nulls last), '[]')
     from sg s left join comp_meta m on m.nm = s.nm left join pr o on o.nm_id = s.own_nm cross join lateral (select comp_attr_cmp(s.own_nm, s.nm) am) a
     where s.own_nm = p_own and not exists (select 1 from w where w.own_nm = s.own_nm and w.comp_nm = s.nm)),
  'feed', (select jsonb_build_object('at', l.finished_at, 'st', l.status, 'err', l.error) from sync_log l where l.source = 'wildbox' and l.finished_at is not null order by l.id desc limit 1),
  'feed_ok', greatest((select max(finished_at) from sync_log where source = 'wildbox' and status = 'ok'), (select max(updated_at) from comp_daily where nm in (select comp_nm from w))),
  'today', (now() at time zone 'Europe/Moscow')::date) $f$;

create or replace function comp_act(p_member text, p_edit boolean, p_cabs uuid[], p_action text, a jsonb) returns jsonb language plpgsql security definer set search_path = public as $f$
declare v_cab uuid := (a->>'cab')::uuid; v_own bigint := nullif(a->>'own', '')::bigint; v_nms bigint[]; v_kind text := nullif(a->>'kind', ''); v_to text; n int := 0; r record; k text; v_open int;
begin
  if v_cab is null or not v_cab = any(p_cabs) then raise exception 'Нет доступа к этому кабинету'; end if;
  if p_action = 'state' then return comp_state(v_cab, v_own); end if;
  if p_action = 'photos' then return comp_photo_batch((select coalesce(array_agg(x::bigint), '{}') from (select x from jsonb_array_elements_text(coalesce(a->'nms', '[]')) x limit 60) t))::jsonb; end if;
  if not p_edit then raise exception 'У вас доступ только для просмотра'; end if;
  if v_kind is not null and v_kind not in ('direct','indirect','leader') then raise exception 'Неизвестный тип конкурента'; end if;
  select coalesce(array_agg(distinct x::bigint), '{}') into v_nms from (select x from jsonb_array_elements_text(coalesce(a->'nms', '[]')) x where x ~ '^\d{5,12}$' limit 200) t;
  if v_own is not null and not exists (select 1 from products where cabinet_id = v_cab and nm_id = v_own) then raise exception 'Этого артикула нет в кабинете'; end if;

  if p_action = 'search' then   -- nms = свои артикулы
    if cardinality(v_nms) = 0 then raise exception 'Выберите хотя бы один свой артикул'; end if;
    if jsonb_array_length(coalesce(a->'by', '[]')) = 0 then raise exception 'Выберите, где искать'; end if;
    if exists (select 1 from unnest(v_nms) x where not exists (select 1 from products p where p.cabinet_id = v_cab and p.nm_id = x)) then raise exception 'Этого артикула нет в кабинете'; end if;
    if (a->>'pf')::numeric > (a->>'pt')::numeric then raise exception 'Цена «от» больше цены «до»'; end if;
    select count(*) into v_open from comp_req where cabinet_id = v_cab and done_at is null;
    if v_open + cardinality(v_nms) * jsonb_array_length(a->'by') > 60 then raise exception 'Слишком много поисков в очереди: сейчас %, можно не больше 60 на кабинет', v_open; end if;
    insert into comp_own (cabinet_id, nm_id, active) select v_cab, x, true from unnest(v_nms) x on conflict (cabinet_id, nm_id) do update set active = true;
    update comp_watch set active = true where cabinet_id = v_cab and own_nm = any(v_nms) and status = 'confirmed';
    for k in select x from jsonb_array_elements_text(a->'by') x where x in ('article','query','category') loop
      insert into comp_req (cabinet_id, own_nm, kind, q, price_from, price_to, requested_at, requested_by)
      select v_cab, p.nm_id, k, case k when 'query' then coalesce(nullif(trim(left(a->>'q', 120)), ''), pq.query) when 'category' then p.subject end, (a->>'pf')::numeric, (a->>'pt')::numeric, now(), p_member
        from products p left join plan_query pq on pq.cabinet_id = p.cabinet_id and pq.nm_id = p.nm_id
        where p.cabinet_id = v_cab and p.nm_id = any(v_nms) and (k <> 'query' or coalesce(nullif(trim(a->>'q'), ''), pq.query) is not null)
      on conflict (cabinet_id, own_nm, kind) do update set q = excluded.q, price_from = excluded.price_from, price_to = excluded.price_to, requested_at = now(), requested_by = excluded.requested_by, done_at = null, tries = 0, error = null, found = null;
      get diagnostics v_open = row_count; n := n + v_open;
    end loop;
    if n = 0 then raise exception 'У выбранных артикулов нет главного запроса: впишите его'; end if;

  elsif p_action = 'decide' then
    v_to := a->>'to';
    if v_own is null or cardinality(v_nms) = 0 then raise exception 'Не выбраны конкуренты'; end if;
    if v_to = 'confirm' then
      insert into comp_watch (cabinet_id, own_nm, comp_nm, kind, status, active, decided_by, decided_at)
      select v_cab, v_own, x, coalesce(v_kind, (select w.kind from comp_watch w where w.cabinet_id = v_cab and w.own_nm = v_own and w.comp_nm = x),
         (select comp_kind_guess(p.subject, wp.disc_price, coalesce(s.subject, m.subject), s.price, s.phd, s.via, comp_attr_cmp(v_own, x))->>'k' from comp_suggest s left join comp_meta m on m.nm = s.nm join products p on p.cabinet_id = v_cab and p.nm_id = v_own left join wb_prices wp on wp.cabinet_id = v_cab and wp.nm_id = v_own where s.cabinet_id = v_cab and s.own_nm = v_own and s.nm = x)),
        'confirmed', true, p_member, now() from unnest(v_nms) x
        where exists (select 1 from comp_suggest s where s.cabinet_id = v_cab and s.own_nm = v_own and s.nm = x) or exists (select 1 from comp_watch w where w.cabinet_id = v_cab and w.own_nm = v_own and w.comp_nm = x)
      on conflict on constraint comp_watch_pair_key do update set kind = coalesce(excluded.kind, comp_watch.kind), status = 'confirmed', active = true, decided_by = excluded.decided_by, decided_at = now();
      get diagnostics n = row_count;
      update comp_suggest set rejected_at = null, rejected_by = null where cabinet_id = v_cab and own_nm = v_own and nm = any(v_nms);
    elsif v_to = 'exclude' then
      update comp_watch set status = 'excluded', active = false, decided_by = p_member, decided_at = now() where cabinet_id = v_cab and own_nm = v_own and comp_nm = any(v_nms);
      update comp_suggest set rejected_at = now(), rejected_by = p_member where cabinet_id = v_cab and own_nm = v_own and nm = any(v_nms);
    elsif v_to = 'restore' then
      update comp_watch set status = 'candidate', active = false, decided_by = p_member, decided_at = now() where cabinet_id = v_cab and own_nm = v_own and comp_nm = any(v_nms);
      update comp_suggest set rejected_at = null, rejected_by = null where cabinet_id = v_cab and own_nm = v_own and nm = any(v_nms);
    else raise exception 'Неизвестное действие'; end if;

  elsif p_action = 'add' then
    if v_own is null then raise exception 'Выберите свой артикул, с которым сравнивать'; end if;
    if cardinality(v_nms) = 0 then raise exception 'Впишите артикулы WB или ссылки на карточки'; end if;
    if exists (select 1 from products where nm_id = any(v_nms) and cabinet_id = v_cab) then raise exception 'В списке есть ваш собственный артикул'; end if;
    insert into comp_own (cabinet_id, nm_id, active) values (v_cab, v_own, true) on conflict (cabinet_id, nm_id) do update set active = true;
    update comp_watch w set own_nm = v_own where w.cabinet_id = v_cab and w.own_nm is null and w.comp_nm = any(v_nms) and not exists (select 1 from comp_watch z where z.cabinet_id = v_cab and z.own_nm = v_own and z.comp_nm = w.comp_nm);
    insert into comp_watch (cabinet_id, own_nm, comp_nm, kind, note, status, active, decided_by, decided_at)
    select v_cab, v_own, x, coalesce(v_kind, 'direct'), nullif(left(trim(a->>'note'), 120), ''), 'confirmed', true, p_member, now() from unnest(v_nms) x
    on conflict on constraint comp_watch_pair_key do update set kind = excluded.kind, note = coalesce(excluded.note, comp_watch.note), status = 'confirmed', active = true, decided_by = excluded.decided_by, decided_at = now();
    get diagnostics n = row_count;
    update comp_suggest set rejected_at = null, rejected_by = null where cabinet_id = v_cab and own_nm = v_own and nm = any(v_nms);

  elsif p_action = 'attach' then   -- привязать прежнего конкурента без артикула к своему товару
    if v_own is null then raise exception 'Выберите свой артикул'; end if;
    if exists (select 1 from comp_watch w join comp_watch z on z.cabinet_id = w.cabinet_id and z.comp_nm = w.comp_nm and z.own_nm = v_own where w.id = (a->>'id')::uuid and w.cabinet_id = v_cab) then raise exception 'Этот конкурент уже есть у выбранного артикула'; end if;
    insert into comp_own (cabinet_id, nm_id, active) values (v_cab, v_own, true) on conflict (cabinet_id, nm_id) do update set active = true;
    update comp_watch set own_nm = v_own, decided_by = p_member, decided_at = now() where id = (a->>'id')::uuid and cabinet_id = v_cab and own_nm is null;
    get diagnostics n = row_count;

  elsif p_action = 'detach' then   -- исключить конкурента, который ни к чему не привязан
    update comp_watch set active = false, status = 'excluded', decided_by = p_member, decided_at = now() where id = (a->>'id')::uuid and cabinet_id = v_cab;
    get diagnostics n = row_count;

  elsif p_action = 'own_off' then
    if v_own is null then raise exception 'Не выбран артикул'; end if;
    perform comp_own_off(v_cab, v_own);
    update comp_req set done_at = now(), error = 'отменён' where cabinet_id = v_cab and own_nm = v_own and done_at is null;
    v_own := null;
  else raise exception 'Неизвестное действие';
  end if;
  return comp_state(v_cab, coalesce(nullif(a->>'view', '')::bigint, v_own)) || jsonb_build_object('n', n);
end $f$;

create or replace function comp_remote(p_code text, p_action text, p_args jsonb) returns jsonb language plpgsql security definer set search_path = public as $f$
declare m jsonb := team_auth(p_code)::jsonb; o boolean; s jsonb;
begin
  if m is null then raise exception 'Код не найден или доступ отключён'; end if;
  o := m->>'role' = 'owner'; s := m->'perms'->'s';
  if not o and jsonb_typeof(s) = 'array' and not s ? 'sales' then raise exception 'Этот раздел вам не открыт'; end if;
  return comp_act(m->>'name', o or coalesce((m->'perms'->>'edit')::boolean, true), (select coalesce(array_agg(t::uuid), '{}') from jsonb_array_elements_text(m->'cabinets') t), p_action, coalesce(p_args, '{}'));
end $f$;
create or replace function comp_local(p_action text, p_args jsonb) returns jsonb language sql security definer set search_path = public as $f$
  select comp_act('Руководитель', true, (select array_agg(id) from cabinets where is_active), p_action, coalesce(p_args, '{}')) $f$;

-- 5. Загрузка из Wildbox (вызывает только задание по расписанию): запись через функции, чтобы были журнал, повторы и защита истории
create or replace function comp_queue() returns jsonb language sql stable security definer set search_path = public as $f$
  select coalesce(jsonb_agg(x order by x.requested_at), '[]') from (select r.cabinet_id, c.name cabinet, r.own_nm, r.kind, r.q, r.price_from, r.price_to, r.tries, r.requested_at, p.subject own_subject, w.disc_price own_price
    from comp_req r join cabinets c on c.id = r.cabinet_id and c.is_active join products p on p.cabinet_id = r.cabinet_id and p.nm_id = r.own_nm left join wb_prices w on w.cabinet_id = r.cabinet_id and w.nm_id = r.own_nm
    where r.done_at is null and r.tries < 3 order by r.requested_at limit 60) x $f$;
create or replace function comp_load_suggest(p_cab uuid, p_own bigint, p_rel text, p_rows jsonb) returns int language plpgsql security definer set search_path = public as $f$
declare n int;
begin
  insert into comp_suggest (cabinet_id, own_nm, nm, name, brand, seller, subject, price, orders30, proceeds30, rating, reviews, qty, pos, is_ad, rel, via, updated_at)
  select distinct on (x.nm) p_cab, p_own, x.nm, x.name, x.brand, x.seller, x.subject, x.price, x.orders, x.proceeds, x.rating, x.reviews, x.qty, x.pos, x.ad, p_rel, array[p_rel], now()
    from jsonb_to_recordset(p_rows) x(nm bigint, name text, brand text, seller text, subject text, price numeric, orders numeric, proceeds numeric, rating numeric, reviews numeric, qty numeric, pos int, ad boolean)
    where x.nm > 0 and not exists (select 1 from products p where p.nm_id = x.nm)
  on conflict (cabinet_id, own_nm, nm) do update set name = coalesce(excluded.name, comp_suggest.name), brand = coalesce(excluded.brand, comp_suggest.brand), seller = coalesce(excluded.seller, comp_suggest.seller), subject = coalesce(excluded.subject, comp_suggest.subject),
    price = excluded.price, orders30 = excluded.orders30, proceeds30 = excluded.proceeds30, rating = excluded.rating, reviews = coalesce(excluded.reviews, comp_suggest.reviews), qty = coalesce(excluded.qty, comp_suggest.qty),
    pos = case when p_rel = 'query' then excluded.pos else comp_suggest.pos end, is_ad = case when p_rel = 'query' then excluded.is_ad else comp_suggest.is_ad end,
    via = (select array_agg(distinct v) from unnest(comp_suggest.via || excluded.via) v), updated_at = now();
  get diagnostics n = row_count; return n;
end $f$;
create or replace function comp_req_done(p_cab uuid, p_own bigint, p_kind text, p_found int, p_error text) returns void language sql security definer set search_path = public as $f$
  update comp_req set tries = tries + 1, found = p_found, error = left(p_error, 300), done_at = case when p_error is null or tries >= 2 then now() end where cabinet_id = p_cab and own_nm = p_own and kind = p_kind $f$;
create or replace function comp_load_names(p_brands jsonb, p_sellers jsonb, p_rows jsonb) returns int language plpgsql security definer set search_path = public as $f$
declare n int;
begin  -- p_rows: [{nm, b, s}] номера бренда и продавца; справочники номер → название
  update comp_suggest c set brand = coalesce(p_brands->>(x->>'b'), c.brand), seller = coalesce(p_sellers->>(x->>'s'), c.seller) from jsonb_array_elements(p_rows) x where c.nm = (x->>'nm')::bigint;
  get diagnostics n = row_count; return n;
end $f$;
create or replace function comp_load_daily(p_rows jsonb) returns int language plpgsql security definer set search_path = public as $f$
declare n int;
begin
  insert into comp_daily (nm, d, price, old_price, discount, qty, orders, proceeds, rating, reviews, source, reliability, updated_at)
  select x.nm, x.d, x.price, x.old_price, x.discount, x.qty, x.orders, x.proceeds, x.rating, x.reviews, 'wildbox', 'estimate', now()
    from jsonb_to_recordset(p_rows) x(nm bigint, d date, price numeric, old_price numeric, discount numeric, qty numeric, orders numeric, proceeds numeric, rating numeric, reviews numeric)
  on conflict (nm, d) do update set price = excluded.price, old_price = coalesce(excluded.old_price, comp_daily.old_price), discount = excluded.discount, qty = excluded.qty, orders = excluded.orders, proceeds = excluded.proceeds, rating = excluded.rating, reviews = excluded.reviews, updated_at = now();
  get diagnostics n = row_count; return n;
end $f$;
create or replace function comp_feed_log(p_started timestamptz, p_status text, p_rows int, p_error text) returns void language sql security definer set search_path = public as $f$
  insert into sync_log (source, started_at, finished_at, status, rows_loaded, error) values ('wildbox', p_started, now(), p_status, p_rows, left(p_error, 500)) $f$;

do $$ declare r record; begin
  for r in select p.oid::regprocedure f from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'comp\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', r.f); execute format('grant execute on function %s to service_role', r.f);
  end loop; end $$;
