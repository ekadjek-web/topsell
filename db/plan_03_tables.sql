-- План продаж · 3. Планы, неизменяемые прогнозы, правки, утверждения, ручные данные, проверка точности
create table if not exists plans(
  id uuid primary key default gen_random_uuid(), cabinet_id uuid not null references cabinets(id) on delete cascade, name text not null,
  date_from date not null, date_to date not null, growth_pct numeric not null default 0, nms bigint[] not null,
  status text not null default 'draft' check (status in ('draft','review','approved','archived')),
  lead_days int not null default 21, safety_days int not null default 14, manager text, forecast_id uuid, totals jsonb,
  created_by text not null, created_at timestamptz not null default now(), updated_at timestamptz not null default now(), check (date_to>=date_from and date_to-date_from<=370));
create index if not exists plans_cab on plans(cabinet_id, date_from);
create table if not exists plan_forecasts(
  id uuid primary key default gen_random_uuid(), plan_id uuid not null references plans(id) on delete cascade, version int not null, asof date not null,
  date_from date not null, date_to date not null, algo_version text not null, prm jsonb not null, sources jsonb not null, reason text, created_by text not null, created_at timestamptz not null default now(), unique(plan_id,version));
create table if not exists plan_forecast_items(
  forecast_id uuid not null references plan_forecasts(id) on delete cascade, nm_id bigint not null, kind text not null, qty int not null, lo int not null, hi int not null,
  score int not null, reasons jsonb not null, months jsonb not null, daily int[] not null, coefs jsonb not null, unit jsonb not null, ad_budget numeric not null default 0, fin jsonb not null, primary key(forecast_id,nm_id));
create table if not exists plan_items(
  plan_id uuid not null references plans(id) on delete cascade, nm_id bigint not null, growth_pct numeric, qty_month jsonb not null default '{}', price numeric, ad_budget numeric, target_drr numeric, supply_date date,
  updated_by text, updated_at timestamptz not null default now(), primary key(plan_id,nm_id));
create table if not exists plan_changes(
  id bigint generated always as identity primary key, plan_id uuid not null references plans(id) on delete cascade, nm_id bigint, field text not null, old_value text, new_value text, reason text not null, author text not null, at timestamptz not null default now());
create index if not exists plan_changes_plan on plan_changes(plan_id, at desc);
create table if not exists plan_approvals(
  id bigint generated always as identity primary key, plan_id uuid not null references plans(id) on delete cascade, forecast_id uuid not null, approved_by text not null, comment text, snapshot jsonb not null, at timestamptz not null default now());
create table if not exists plan_inputs(
  id bigint generated always as identity primary key, cabinet_id uuid not null references cabinets(id) on delete cascade, nm_id bigint not null, key text not null check (key in ('cogs','query','launch_date','analogs','launch_ads')),
  value text, reason text, author text not null, at timestamptz not null default now());
create index if not exists plan_inputs_k on plan_inputs(cabinet_id,nm_id,key,at desc);
create table if not exists plan_backtest(
  cabinet_id uuid not null references cabinets(id) on delete cascade, algo_version text not null, asof date not null, month date not null, nm_id bigint not null, subject text, kind text, fcst numeric not null, naive numeric, fact numeric not null, run_at timestamptz not null default now(),
  primary key(cabinet_id,algo_version,asof,month,nm_id));
comment on table plans is 'План продаж: планы'; comment on table plan_forecasts is 'План продаж: версии автоматического прогноза, изменить нельзя';
comment on table plan_forecast_items is 'План продаж: прогноз по артикулам, изменить нельзя'; comment on table plan_items is 'План продаж: правки управляемого плана по артикулам';
comment on table plan_changes is 'План продаж: журнал правок, только добавление'; comment on table plan_approvals is 'План продаж: снимки утверждённых планов, только добавление';
comment on table plan_inputs is 'План продаж: ручные данные с историей (последняя запись действует)'; comment on table plan_backtest is 'План продаж: проверка прогноза на прошедших месяцах';
do $$ declare t text; begin foreach t in array array['plans','plan_forecasts','plan_forecast_items','plan_items','plan_changes','plan_approvals','plan_inputs','plan_backtest'] loop
  execute format('alter table %I enable row level security',t); execute format('revoke all on %I from anon, authenticated',t); end loop; end $$;
-- неизменяемость: обновить прогноз, журнал и снимки нельзя никому
create or replace function plan_immutable() returns trigger language plpgsql set search_path=public as $f$ begin raise exception 'Запись «%» неизменяемая: её нельзя исправить', tg_table_name; end $f$;
do $$ declare t text; begin foreach t in array array['plan_forecasts','plan_forecast_items','plan_changes','plan_approvals','plan_inputs'] loop
  execute format('create or replace trigger %I before update on %I for each row execute function plan_immutable()', t||'_ro', t); end loop; end $$;
