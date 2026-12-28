-- Анализ конкурентов: новая карточка, которой ещё нет в базе Wildbox, ждёт, а не считается ошибкой.
-- Раньше после трёх попыток поиск по ней прекращался навсегда, а раздел показывал красную плашку.
alter table comp_req add column if not exists wait_note text;
create or replace function comp_req_wait(p_cab uuid, p_own bigint, p_kind text, p_note text) returns void language sql security definer set search_path = public as $f$
  update comp_req set wait_note = left(coalesce(p_note, 'Карточки ещё нет в базе Wildbox'), 300), error = null, found = null, tries = 0, done_at = null where cabinet_id = p_cab and own_nm = p_own and kind = p_kind $f$;
create or replace function comp_req_done(p_cab uuid, p_own bigint, p_kind text, p_found int, p_error text) returns void language sql security definer set search_path = public as $f$
  update comp_req set tries = tries + 1, found = p_found, error = left(p_error, 300), wait_note = null, done_at = case when p_error is null or tries >= 2 then now() end where cabinet_id = p_cab and own_nm = p_own and kind = p_kind $f$;
create or replace function comp_queue() returns jsonb language sql stable security definer set search_path = public as $f$
  select coalesce(jsonb_agg(x order by x.waiting, x.requested_at), '[]') from (select r.cabinet_id, c.name cabinet, r.own_nm, r.kind, r.q, r.price_from, r.price_to, r.tries, r.requested_at, r.wait_note is not null waiting, p.subject own_subject, w.disc_price own_price
    from comp_req r join cabinets c on c.id = r.cabinet_id and c.is_active join products p on p.cabinet_id = r.cabinet_id and p.nm_id = r.own_nm left join wb_prices w on w.cabinet_id = r.cabinet_id and w.nm_id = r.own_nm
    where r.done_at is null and r.tries < 3 order by r.wait_note is not null, r.requested_at limit 60) x $f$;
create or replace function comp_attr_todo(p_limit int) returns table(nm bigint, kind text) language sql stable security definer set search_path = public as $f$
  select x.nm, x.kind from (
    select o.nm_id nm, 'own' kind, 0 pr from comp_own o where o.active and not exists (select 1 from comp_req r where r.own_nm = o.nm_id and r.wait_note is not null)
    union select s.nm, 'cand', 1 from comp_suggest s where s.phd is not null and s.phd <= 18
  ) x where not exists (select 1 from comp_attrs a where a.nm = x.nm and a.updated_at > now() - interval '30 days')
  order by x.pr limit p_limit $f$;
-- comp_state отдаёт признак ожидания полем wait
do $$ declare d text := pg_get_functiondef('comp_state(uuid,bigint)'::regprocedure); n text;
begin
  n := replace(d, $q$'err', r.error, 'tries', r.tries)$q$, $q$'err', r.error, 'wait', r.wait_note, 'tries', r.tries)$q$);
  if n = d and position($q$'wait', r.wait_note$q$ in d) = 0 then raise exception 'comp_state: место не найдено'; end if;
  execute n;
end $$;
revoke all on function comp_req_wait(uuid, bigint, text, text), comp_req_done(uuid, bigint, text, int, text), comp_queue(), comp_attr_todo(int) from public, anon, authenticated;
grant execute on function comp_req_wait(uuid, bigint, text, text), comp_req_done(uuid, bigint, text, int, text), comp_queue(), comp_attr_todo(int) to service_role;
select comp_req_wait(cabinet_id, own_nm, kind, null) from comp_req where error like 'Артикула ещё нет в базе Wildbox%';
