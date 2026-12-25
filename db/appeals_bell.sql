-- Колокольчик ответов на обращения. WB не отдаёт ответы поддержки продавцам не из РФ (403 countryError),
-- поэтому ответ отмечает человек, а колокольчик напоминает проверить поданное обращение через 2 дня.
alter table appeals add column if not exists title text, add column if not exists checked_at date, add column if not exists created_at timestamptz not null default now();

create or replace function set_appeal(p_cabinet uuid, p_kind text, p_ref text, p_status text, p_ticket text default null, p_refund numeric default null, p_note text default null)
returns text language plpgsql security definer set search_path to 'public' as $$
begin
  if p_kind not in ('penalty','lost','supply','delay','letter') or p_status not in ('new','filed','answered','won','partial','lost','skip') then raise exception 'bad args'; end if;
  insert into appeals (cabinet_id, kind, ref, status, filed_at, ticket, refund, note, updated_at)
  values (p_cabinet, p_kind, p_ref, p_status, case when p_status in ('filed','answered') then current_date end, p_ticket, p_refund, p_note, now())
  on conflict (cabinet_id, kind, ref) do update set status = excluded.status,
    filed_at = case when excluded.status in ('filed','answered') and appeals.filed_at is null then current_date when excluded.status = 'new' then null else appeals.filed_at end,
    checked_at = case when excluded.status = 'new' then null else appeals.checked_at end,
    ticket = coalesce(excluded.ticket, appeals.ticket), refund = coalesce(excluded.refund, appeals.refund), note = coalesce(excluded.note, appeals.note), updated_at = now();
  return 'ok';
end $$;

-- написанные обращения и всё поданное, по списку кабинетов; due = пора проверить ответ
create or replace function appeal_board(p_cabs uuid[]) returns json language sql stable security definer set search_path to 'public' as $$
select coalesce(json_agg(x order by x.ord, x.filed_at nulls last, x.created_at desc), '[]') from (
  select a.cabinet_id, c.name cab, a.kind, a.ref, a.status, a.title, a.ticket, a.filed_at, a.checked_at, a.created_at, a.updated_at, q.today - a.filed_at days,
    (a.status = 'filed' and greatest(a.filed_at, a.checked_at) <= q.today - 2) due,
    case when a.status = 'answered' then 0 when a.status = 'filed' and greatest(a.filed_at, a.checked_at) <= q.today - 2 then 1 when a.status = 'filed' then 2 when a.status = 'new' then 3 else 4 end ord
  from appeals a join cabinets c on c.id = a.cabinet_id and c.is_active, (select (now() at time zone 'Asia/Bishkek')::date today) q
  where a.cabinet_id = any(p_cabs) and (a.kind = 'letter' or a.status in ('filed','answered'))
  order by ord, a.updated_at desc limit 300) x
$$;

create or replace function appeal_act(p_cab uuid, p jsonb) returns json language plpgsql security definer set search_path to 'public' as $$
declare op text := p->>'op'; v_kind text := p->>'kind'; v_ref text := p->>'ref'; v_today date := (now() at time zone 'Asia/Bishkek')::date;
  v_title text := nullif(btrim(left(p->>'title', 200)), ''); v_ticket text := nullif(btrim(left(p->>'ticket', 60)), ''); v_date date := nullif(p->>'filed_at', '')::date;
begin
  if op = 'add' then
    if v_title is null then raise exception 'Напишите, о чём обращение'; end if;
    if v_date > v_today then raise exception 'Дата отправки не может быть в будущем'; end if;
    insert into appeals (cabinet_id, kind, ref, status, title, ticket, filed_at) values (p_cab, 'letter', gen_random_uuid()::text, case when v_date is null then 'new' else 'filed' end, v_title, v_ticket, v_date);
    return '{"ok":true}';
  end if;
  update appeals set
    status = case when op = 'file' then 'filed' when op = 'checked' then status when op in ('answered','won','partial','lost','skip') then op
      when op = 'back' then case when status = 'filed' then 'new' when status = 'answered' then 'filed' when filed_at is null then 'new' else 'answered' end end,
    filed_at = case when op = 'file' then v_today when op = 'back' and status = 'filed' then null else filed_at end,
    checked_at = case when op in ('checked','answered') then v_today when op = 'file' or (op = 'back' and status = 'filed') then null else checked_at end,
    ticket = coalesce(v_ticket, ticket), updated_at = now()
  where cabinet_id = p_cab and kind = v_kind and ref = v_ref and op in ('file','checked','answered','won','partial','lost','skip','back');
  if not found then raise exception 'Обращение не найдено'; end if;
  return '{"ok":true}';
end $$;

-- вход для сайта по коду-приглашению: раздел «Документы», только свои кабинеты, менять — при праве на изменения
create or replace function appeal_remote(p_code text, p_action text, p_args jsonb) returns json language plpgsql security definer set search_path to 'public' as $$
declare m jsonb := team_auth(p_code)::jsonb; s jsonb; c text := p_args->>'cab';
begin
  if m is null then raise exception 'Код не найден или доступ отключён'; end if; s := m->'perms'->'s';
  if m->>'role' <> 'owner' and jsonb_typeof(s) = 'array' and not s ? 'docs' then raise exception 'Этот раздел вам не открыт'; end if;
  if p_action = 'apl_board' then return appeal_board(array(select t::uuid from jsonb_array_elements_text(m->'cabinets') t)); end if;
  if p_action = 'apl_act' then
    if m->>'role' <> 'owner' and m->'perms'->>'edit' = 'false' then raise exception 'У вас доступ только для просмотра'; end if;
    if c is null or not exists (select 1 from jsonb_array_elements_text(m->'cabinets') t where t = c) then raise exception 'Нет доступа к этому кабинету'; end if;
    return appeal_act(c::uuid, p_args);
  end if;
  raise exception 'unknown action';
end $$;
revoke all on function appeal_board(uuid[]), appeal_act(uuid, jsonb), appeal_remote(text, text, jsonb) from public, anon, authenticated;
