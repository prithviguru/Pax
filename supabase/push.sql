-- Pax notifications on your phones, straight from Supabase (no Claude involved).
--
-- Each phone that turns on notifications in Pax (Household > Notifications) saves its push address
-- here, tagged with its household and who's holding it. The pax-push Edge Function
-- (supabase/functions/pax-push) does the sending; a timer below calls it every Sunday so anyone who
-- hasn't picked next week's dinners gets a nudge at 5:42pm New York time.
--
-- Run once in the SQL editor, after households.sql. Safe to run again.

create extension if not exists pg_cron;   -- the timer
create extension if not exists pg_net;    -- lets the timer call the function

-- ---------- where each phone can be reached ----------
create table if not exists public.push_subscriptions (
  endpoint      text primary key,          -- the phone's push address (Apple's or Google's push service)
  household_id  uuid not null references public.households (id) on delete cascade,
  person        text not null,             -- the household profile key, e.g. "nihal"
  user_id       uuid,
  subscription  jsonb not null,            -- endpoint plus the phone's encryption keys
  created_at    timestamptz not null default now(),
  last_sent_at  timestamptz
);
create index if not exists push_subscriptions_household_idx on public.push_subscriptions (household_id, person);
alter table public.push_subscriptions enable row level security;
-- No policies: phones only touch this through the functions below; the Edge Function uses the service key.

-- ---------- private settings only the Edge Function reads ----------
-- 'vapid' (the function's signing keys, made on its first run) and 'cron' (a password the timer
-- sends, so nobody else can trigger a send).
create table if not exists public.pax_secrets (key text primary key, value jsonb not null);
alter table public.pax_secrets enable row level security;
insert into public.pax_secrets (key, value) values ('cron', to_jsonb(public.pax_code(30)))
on conflict (key) do nothing;
grant select, insert, update on public.push_subscriptions, public.pax_secrets to service_role;
grant delete on public.push_subscriptions to service_role;

-- This phone turns notifications on for `p_person` in its household (or updates who it belongs to).
create or replace function public.save_push_subscription(p_person text, p_subscription jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare h uuid := public.my_household();
begin
  if h is null then raise exception 'not in a household'; end if;
  if nullif(p_subscription ->> 'endpoint', '') is null then raise exception 'no push address'; end if;
  insert into public.push_subscriptions (endpoint, household_id, person, user_id, subscription)
  values (p_subscription ->> 'endpoint', h, lower(trim(p_person)), auth.uid(), p_subscription)
  on conflict (endpoint) do update set household_id = excluded.household_id, person = excluded.person,
    user_id = excluded.user_id, subscription = excluded.subscription, created_at = now();
end $$;

-- This phone turns notifications off.
create or replace function public.remove_push_subscription(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from public.push_subscriptions where endpoint = p_endpoint and household_id = public.my_household();
$$;

-- Is this phone's push address saved, and for whom?
create or replace function public.push_status(p_endpoint text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('person', person, 'since', created_at, 'lastSent', last_sent_at)
  from public.push_subscriptions where endpoint = p_endpoint and household_id = public.my_household();
$$;

revoke execute on function public.save_push_subscription(text, jsonb), public.remove_push_subscription(text),
  public.push_status(text) from public, anon;
grant execute on function public.save_push_subscription(text, jsonb), public.remove_push_subscription(text),
  public.push_status(text) to authenticated;

-- ---------- the Sunday timer ----------
-- Every hour on Sundays (UTC). The function only sends during 5pm in New York, which keeps it right
-- through daylight saving changes.
do $$ begin
  if exists (select 1 from cron.job where jobname = 'pax-sunday-reminder') then
    perform cron.unschedule('pax-sunday-reminder');
  end if;
end $$;
select cron.schedule('pax-sunday-reminder', '42 * * * 0', $job$
  select net.http_post(
    url := 'https://xzvsxgbsdzwvdmgmclut.supabase.co/functions/v1/pax-push',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-pax-cron', (select value #>> '{}' from public.pax_secrets where key = 'cron')),
    body := '{"job": "sunday"}'::jsonb,
    timeout_milliseconds := 30000);
$job$);
