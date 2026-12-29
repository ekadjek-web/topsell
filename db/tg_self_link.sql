-- Подключение сотрудника к боту по личной ссылке с сайта (Эка, 29.12.2026: новым менеджерам автоматически).
-- Ключ в ссылке выводится из хеша кода доступа: войти по нему на сайт нельзя, после «Новой ссылки» он перестаёт работать.
create or replace function public.tg_link_key(p_hash text) returns text language sql immutable set search_path to 'public', 'extensions' as $$
  select encode(digest('tg:' || p_hash, 'sha256'), 'hex') $$;

create or replace function public.tg_link_info(p_code text) returns json language sql stable security definer set search_path to 'public', 'extensions' as $$
  select json_build_object('linked', exists (select 1 from tg_members t where t.member_id = m.id and t.chat_id is not null),
    'url', 'https://t.me/TOPSELL_Manager24_bot?start=' || tg_link_key(m.code_hash))
  from team_members m where m.code_hash = encode(digest(p_code, 'sha256'), 'hex') and m.active and m.role = 'manager' and coalesce(m.perms->>'role', '') <> 'acc' $$;

-- возвращает сотрудника, если чат подключён; null — ключ не подошёл или этот Telegram уже занят другим
create or replace function public.tg_link_start(p_key text, p_chat bigint, p_username text) returns uuid language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v team_members; u text := lower(nullif(trim(p_username), ''));
begin
  select * into v from team_members m where m.active and m.role = 'manager' and coalesce(m.perms->>'role', '') <> 'acc' and tg_link_key(m.code_hash) = p_key;
  if v.id is null or exists (select 1 from tg_chats c where c.chat_id = p_chat and c.approved) or exists (select 1 from tg_members t where t.chat_id = p_chat and t.member_id <> v.id) then return null; end if;
  if u is null or exists (select 1 from tg_members t where t.username = u and t.member_id <> v.id) then u := 'id' || p_chat; end if;
  insert into tg_members as t (member_id, username, chat_id, kinds, linked_at)
  values (v.id, u, p_chat, case when v.perms->>'role' = 'logist' then array['supply'] else array['dim','budget','morning','evening','tasks'] end, now())
  on conflict (member_id) do update set chat_id = excluded.chat_id, username = excluded.username, linked_at = now(), last_error = null;
  return v.id;
end $$;
revoke all on function public.tg_link_key(text), public.tg_link_info(text), public.tg_link_start(text, bigint, text) from public, anon, authenticated;
