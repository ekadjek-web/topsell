-- Раздел «КИЗ» (Эка, 2026-12-28): GTIN по размерам, свободные коды и заявки на коды маркировки («Текшер»).
-- Самих кодов маркировки в базе нет, только количества.
create table if not exists public.kiz_gtin (
  cabinet_id uuid not null references cabinets(id) on delete cascade, nm_id bigint not null, tech_size text not null,
  gtin text not null check (gtin ~ '^\d{14}$'), updated_at timestamptz not null default now(), primary key (cabinet_id, nm_id, tech_size));
create table if not exists public.kiz_free (
  cabinet_id uuid not null references cabinets(id) on delete cascade, nm_id bigint not null, tech_size text not null,
  qty int not null check (qty >= 0), updated_at timestamptz not null default now(), primary key (cabinet_id, nm_id, tech_size));
create table if not exists public.kiz_orders (
  id uuid primary key default gen_random_uuid(), cabinet_id uuid not null references cabinets(id) on delete cascade,
  status text not null default 'new' check (status in ('new','ordered','ready','done','cancelled')),
  ref text, price numeric check (price >= 0), shop_ids uuid[] not null default '{}', author text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now());
create index if not exists kiz_orders_cab on public.kiz_orders (cabinet_id, created_at desc);
create table if not exists public.kiz_order_items (
  order_id uuid not null references kiz_orders(id) on delete cascade, nm_id bigint not null, tech_size text not null,
  qty int not null check (qty >= 0), used int not null default 0 check (used >= 0), primary key (order_id, nm_id, tech_size));
alter table public.kiz_gtin enable row level security; alter table public.kiz_free enable row level security;
alter table public.kiz_orders enable row level security; alter table public.kiz_order_items enable row level security;
revoke all on public.kiz_gtin, public.kiz_free, public.kiz_orders, public.kiz_order_items from anon, authenticated;

create or replace function public.kiz_board(p_cab uuid) returns json language sql stable security definer set search_path to 'public' as $f$
  select json_build_object(
    'gtin', (select coalesce(json_agg(json_build_array(nm_id, tech_size, gtin)), '[]') from kiz_gtin where cabinet_id = p_cab),
    'free', (select coalesce(json_agg(json_build_array(nm_id, tech_size, qty)), '[]') from kiz_free where cabinet_id = p_cab and qty > 0),
    'orders', (select coalesce(json_agg(json_build_object('id', o.id, 'status', o.status, 'ref', o.ref, 'price', o.price, 'shop', o.shop_ids, 'author', o.author, 'at', o.created_at, 'upd', o.updated_at,
        'items', (select coalesce(json_agg(json_build_array(i.nm_id, i.tech_size, i.qty, i.used)), '[]') from kiz_order_items i where i.order_id = o.id)) order by o.created_at desc), '[]')
      from (select * from kiz_orders where cabinet_id = p_cab order by created_at desc limit 200) o))
$f$;

-- p.op: gtin (items: [nm, размер, gtin | '']), free (nm, ts, qty), create (items: [nm, размер, заказать, взять из свободных]), status (id, to), ref (id, ref)
create or replace function public.kiz_act(p_cab uuid, p jsonb, p_author text default null) returns json language plpgsql security definer set search_path to 'public' as $f$
declare op text := p->>'op'; v_to text := p->>'to'; o kiz_orders; v_id uuid; n int;
begin
  if op = 'gtin' then
    if exists (select 1 from jsonb_array_elements(p->'items') x where x->>2 <> '' and x->>2 !~ '^\d{14}$') then raise exception 'GTIN должен состоять из 14 цифр'; end if;
    if exists (select 1 from jsonb_array_elements(p->'items') x where not exists (select 1 from product_sizes s where s.cabinet_id = p_cab and s.nm_id = (x->>0)::bigint and coalesce(s.tech_size, '') = x->>1)) then raise exception 'Такого размера нет в кабинете'; end if;
    delete from kiz_gtin g using jsonb_array_elements(p->'items') x where g.cabinet_id = p_cab and g.nm_id = (x->>0)::bigint and g.tech_size = x->>1 and coalesce(x->>2, '') = '';
    insert into kiz_gtin (cabinet_id, nm_id, tech_size, gtin)
      select distinct on (1, 2, 3) p_cab, (x->>0)::bigint, x->>1, x->>2 from jsonb_array_elements(p->'items') x where x->>2 <> ''
      on conflict (cabinet_id, nm_id, tech_size) do update set gtin = excluded.gtin, updated_at = now();
  elsif op = 'free' then
    if not exists (select 1 from product_sizes s where s.cabinet_id = p_cab and s.nm_id = (p->>'nm')::bigint and coalesce(s.tech_size, '') = p->>'ts') then raise exception 'Такого размера нет в кабинете'; end if;
    insert into kiz_free (cabinet_id, nm_id, tech_size, qty) values (p_cab, (p->>'nm')::bigint, p->>'ts', greatest(0, (p->>'qty')::int))
      on conflict (cabinet_id, nm_id, tech_size) do update set qty = excluded.qty, updated_at = now();
  elsif op = 'create' then
    if exists (select 1 from jsonb_array_elements(p->'items') x where not exists (select 1 from product_sizes s where s.cabinet_id = p_cab and s.nm_id = (x->>0)::bigint and coalesce(s.tech_size, '') = x->>1)) then raise exception 'Такого размера нет в кабинете'; end if;
    insert into kiz_orders (cabinet_id, price, author, shop_ids) values (p_cab, nullif(p->>'price', '')::numeric, left(p_author, 80),
      array(select s.id from supply_orders s where s.cabinet_id = p_cab and s.id::text in (select jsonb_array_elements_text(coalesce(p->'shop', '[]'))))) returning id into v_id;
    insert into kiz_order_items (order_id, nm_id, tech_size, qty, used)
      select v_id, (x->>0)::bigint, x->>1, (x->>2)::int, (x->>3)::int from jsonb_array_elements(p->'items') x where (x->>2)::int + (x->>3)::int > 0;
    get diagnostics n = row_count; if n = 0 then raise exception 'В заявке нет ни одного кода'; end if;
    -- свободные коды, ушедшие в заявку, списываем; если их уже забрал другой сотрудник, заявка не создаётся
    if exists (select 1 from kiz_order_items i left join kiz_free f on f.cabinet_id = p_cab and f.nm_id = i.nm_id and f.tech_size = i.tech_size where i.order_id = v_id and i.used > coalesce(f.qty, 0)) then
      raise exception 'Остаток свободных кодов изменился, проверьте заявку ещё раз'; end if;
    update kiz_free f set qty = f.qty - i.used, updated_at = now() from kiz_order_items i where i.order_id = v_id and i.used > 0 and f.cabinet_id = p_cab and f.nm_id = i.nm_id and f.tech_size = i.tech_size;
    return json_build_object('ok', true, 'id', v_id);
  elsif op in ('status', 'ref') then
    select * into o from kiz_orders where id = (p->>'id')::uuid and cabinet_id = p_cab for update;
    if not found then raise exception 'Заявка не найдена'; end if;
    if op = 'ref' then update kiz_orders set ref = nullif(btrim(left(p->>'ref', 60)), ''), updated_at = now() where id = o.id; return '{"ok":true}'; end if;
    if o.status = 'cancelled' then raise exception 'Заявка уже отменена'; end if;
    if v_to is null or v_to not in ('new','ordered','ready','done','cancelled') then raise exception 'bad status'; end if;
    if v_to = 'cancelled' then   -- взятые свободные коды возвращаются
      insert into kiz_free (cabinet_id, nm_id, tech_size, qty) select p_cab, nm_id, tech_size, used from kiz_order_items where order_id = o.id and used > 0
        on conflict (cabinet_id, nm_id, tech_size) do update set qty = kiz_free.qty + excluded.qty, updated_at = now();
    end if;
    update kiz_orders set status = v_to, updated_at = now() where id = o.id;
  else raise exception 'unknown action'; end if;
  return '{"ok":true}';
end $f$;

-- вход для сайта по коду-приглашению: раздел «Поставки», только свои кабинеты, менять — при праве на изменения
create or replace function public.kiz_remote(p_code text, p_action text, p_args jsonb) returns json language plpgsql security definer set search_path to 'public' as $f$
declare m jsonb := team_auth(p_code)::jsonb; s jsonb; c text := p_args->>'cab';
begin
  if m is null then raise exception 'Код не найден или доступ отключён'; end if; s := m->'perms'->'s';
  if m->>'role' <> 'owner' and jsonb_typeof(s) = 'array' and not s ? 'supply' then raise exception 'Этот раздел вам не открыт'; end if;
  if c is null or not exists (select 1 from jsonb_array_elements_text(m->'cabinets') t where t = c) then raise exception 'Нет доступа к этому кабинету'; end if;
  if p_action = 'kiz_board' then return kiz_board(c::uuid); end if;
  if p_action = 'kiz_act' then
    if m->>'role' <> 'owner' and m->'perms'->>'edit' = 'false' then raise exception 'У вас доступ только для просмотра'; end if;
    return kiz_act(c::uuid, p_args, m->>'name');
  end if;
  raise exception 'unknown action';
end $f$;
revoke all on function public.kiz_board(uuid), public.kiz_act(uuid, jsonb, text), public.kiz_remote(text, text, jsonb) from public, anon, authenticated;
