-- "Add to Pax" adds to a night instead of replacing what's on it.
--
-- Sharing a recipe to a night that already has a dish (planned, picked, shared or your own) now puts
-- it next to that dish, in the night's `extras`. A night with nothing on it, or one marked eating out
-- or ordering in, gets the shared recipe as its dish and becomes a cook night, as before. Sharing the
-- same link to the same night twice doesn't add it twice.
--
-- Run once in the SQL editor, after households.sql. Safe to run again.

create or replace function public.pax_file_shared_link() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  url      text := nullif(trim(new.data ->> 'url'), '');
  night    text := lower(trim(coalesce(new.data ->> 'night', 'tin')));
  who      text := nullif(new.data ->> 'by', '');
  site     text;
  card     jsonb;
  key      text;
  today    date := (now() at time zone 'America/New_York')::date;
  want     int;
  target   date;
  monday   date;
  slot     text;
  npath    text;
  nd       jsonb;     -- what they've changed on that night
  plan     jsonb;     -- what the week's plan says for it
  mode     text;
  bp       jsonb;
  has_dish boolean;
  extras   jsonb;
  stamp    jsonb;
begin
  if new.collection is distinct from 'inbox' then return new; end if;
  if new.path is null then new.path := 'inbox/' || gen_random_uuid(); end if;
  if url is null then return new; end if;

  site := case when url ~* 'tiktok\.com' then 'TikTok' when url ~* 'instagram\.com' then 'Instagram' else 'the web' end;
  key  := left(regexp_replace(regexp_replace(lower(url), '^https?://', ''), '[^a-z0-9]+', '-', 'g'), 150);
  key  := regexp_replace(key, '(^-+|-+$)', '', 'g');
  card := jsonb_build_object(
    'dish', coalesce(nullif(new.data ->> 'title', ''), 'Recipe from ' || site),
    'link', url, 'source', site, 'pending', true, 'savedBy', who,
    'id', 'shared-' || left(key, 40));

  if night like '%tin%' or night = '' then
    insert into public.docs (household_id, path, collection, data)
    values (new.household_id, 'box/' || key, 'box', card || jsonb_build_object('cuisine', 'New'))
      on conflict (household_id, path) do nothing;
    new.data := new.data || jsonb_build_object('status', 'filed', 'filedTo', 'box/' || key);
    return new;
  end if;

  want := array_position(array['mon','tue','wed','thu','fri','sat','sun'], left(night, 3));
  if want is null then
    new.data := new.data || jsonb_build_object('status', 'unknown night'); return new;
  end if;
  target := today + ((want - extract(isodow from today)::int + 7) % 7);
  monday := target - (extract(isodow from target)::int - 1);
  slot   := (array['mon','tue','wed','thu','fri','sat','sun'])[want];
  npath  := 'weeks/' || monday || '/nights/' || slot;
  stamp  := jsonb_build_object('by', who, 'at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));

  -- Is someone already cooking something that night?
  select data into nd from public.docs where household_id = new.household_id and path = npath;
  select data -> 'nights' -> slot into plan from public.docs where household_id = new.household_id and path = 'weeks/' || monday;
  nd   := coalesce(nd, '{}'::jsonb);
  plan := coalesce(plan, '{}'::jsonb);
  mode := coalesce(nullif(nd ->> 'flag', ''), case coalesce(plan ->> 'kind', 'flex') when 'skip' then 'out' else coalesce(plan ->> 'kind', 'flex') end);
  bp   := nd -> 'boxPick';
  has_dish := mode = 'cook' and (
    (jsonb_typeof(bp) = 'object' and coalesce(bp ->> 'blank', 'false') <> 'true' and coalesce(bp ->> 'dish', '') <> '')
    or (jsonb_typeof(plan -> 'options') = 'array' and jsonb_array_length(plan -> 'options') > 0));

  if has_dish then
    extras := case when jsonb_typeof(nd -> 'extras') = 'array' then nd -> 'extras' else '[]'::jsonb end;
    if coalesce(bp ->> 'link', '') <> url and not exists (select 1 from jsonb_array_elements(extras) x where x ->> 'link' = url) then
      extras := extras || jsonb_build_array(card);
    end if;
    perform public.merge_doc(npath, jsonb_build_object('extras', extras) || stamp, new.household_id);
    new.data := new.data || jsonb_build_object('status', 'filed', 'filedTo', npath, 'alongside', true);
    return new;
  end if;

  perform public.merge_doc(npath, jsonb_build_object('boxPick', card, 'flag', 'cook') || stamp, new.household_id);
  new.data := new.data || jsonb_build_object('status', 'filed', 'filedTo', npath);
  return new;
end $$;
