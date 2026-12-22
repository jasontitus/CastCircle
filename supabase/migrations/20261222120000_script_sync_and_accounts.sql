-- Script sync with a revision check and incremental saves, several parts per
-- person, ordered recording saves, and account deletion.
--
-- Additive and idempotent. Installed builds keep working: every existing call
-- (by argument name) still resolves, because new parameters have defaults and
-- the signature they replace is dropped in the same transaction.
--
-- Errors a client is expected to handle carry their own SQLSTATE:
--   CC001  the script changed since p_base_revision   (detail: current revision)
--   CC002  recorded lines would be removed            (detail: JSON list)
--   CC003  the change list does not produce the expected script
--   CC004  another production has these ids           (detail: JSON list)

begin;

-- ── Accounts that still exist ───────────────────────────────
-- A sign-in outlives its deleted account until it expires. Whatever does not
-- depend on a membership or an own production has to ask for the account.
create or replace function public.require_account()
returns void
language plpgsql
security definer
stable
set search_path = public
as $$
begin
  if not exists (select 1 from auth.users u where u.id = auth.uid()) then
    raise exception 'This account no longer exists';
  end if;
end;
$$;

-- ── Script lock ─────────────────────────────────────────────
-- Script writes take this exclusively and recording writes share it, so a take
-- can never be added for a line that is being removed. It covers one
-- production; the table locks it replaces stopped every production.
create or replace function public.lock_production_script(
  p_production_id uuid,
  p_exclusive boolean
)
returns void
language plpgsql
set search_path = public
as $$
declare
  lock_key bigint :=
    hashtextextended('castcircle.script:' || p_production_id::text, 0);
begin
  if p_exclusive then
    perform pg_advisory_xact_lock(lock_key);
  else
    perform pg_advisory_xact_lock_shared(lock_key);
  end if;
end;
$$;

-- SECURITY DEFINER so a direct write cannot fail on the lock helper, which
-- app roles may not call. It only reads script_lines.
create or replace function public.enforce_recording_line_reference()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  line_uuid uuid;
begin
  begin
    line_uuid := new.line_id::uuid;
  exception when invalid_text_representation then
    raise exception 'Recording line_id must be a UUID';
  end;
  perform public.lock_production_script(new.production_id, false);
  if not exists (
    select 1 from public.script_lines sl
    where sl.production_id = new.production_id and sl.id = line_uuid
  ) then
    raise exception 'Recording must reference a script line in its production';
  end if;
  return new;
end;
$$;

-- ── Object names for rows saved before recordings.object_name ──
create or replace function public.recording_object_name_from_url(p_url text)
returns text
language plpgsql
immutable
set search_path = public
as $$
declare
  path text;
begin
  if p_url is null or position('/recordings/' in p_url) = 0 then
    return null;
  end if;
  path := split_part(
    substr(p_url, position('/recordings/' in p_url) + length('/recordings/')),
    '?', 1);
  return (
    select convert_from(string_agg(
      case when part[1] ~ '^%[0-9A-Fa-f]{2}$'
           then decode(substr(part[1], 2), 'hex')
           else convert_to(part[1], 'UTF8') end,
      ''::bytea order by ord), 'UTF8')
    from regexp_matches(path, '%[0-9A-Fa-f]{2}|[^%]+|%', 'g')
      with ordinality as pieces(part, ord)
  );
exception when others then
  return null;  -- not a decodable URL; there is nothing safe to clean up
end;
$$;

-- ── Payload checks shared by both script writers ────────────
create or replace function public.check_script_payload(
  p_production_id uuid,
  p_lines jsonb,
  p_scenes jsonb
)
returns void
language plpgsql
set search_path = public
as $$
declare
  item jsonb;
begin
  if jsonb_typeof(p_lines) is distinct from 'array'
     or jsonb_typeof(p_scenes) is distinct from 'array' then
    raise exception 'Script lines and scenes must be JSON arrays';
  end if;

  for item in select value from jsonb_array_elements(p_lines) loop
    if jsonb_typeof(item) <> 'object'
       or not (item ?& array['id', 'production_id', 'order_index', 'line_number'])
       or (item->>'production_id')::uuid <> p_production_id
       or (item->>'order_index')::integer < 0
       or (item->>'line_number')::integer < 0
       or coalesce(item->>'line_type', 'dialogue') not in
          ('dialogue', 'stageDirection', 'header', 'song')
       or (item ? 'multi_characters'
           and item->'multi_characters' <> 'null'::jsonb
           and jsonb_typeof(item->'multi_characters') <> 'array') then
      raise exception 'Invalid script line payload';
    end if;
    perform (item->>'id')::uuid;
  end loop;

  for item in select value from jsonb_array_elements(p_scenes) loop
    if jsonb_typeof(item) <> 'object'
       or not (item ?& array['id', 'production_id', 'sort_order',
                              'start_line_index', 'end_line_index'])
       or (item->>'production_id')::uuid <> p_production_id
       or (item->>'sort_order')::integer < 0
       or (item->>'start_line_index')::integer < 0
       or (item->>'end_line_index')::integer < (item->>'start_line_index')::integer then
      raise exception 'Invalid script scene payload';
    end if;
    perform (item->>'id')::uuid;
  end loop;

  if exists (
    select 1 from (
      select (value->>'id')::uuid id, count(*)
      from jsonb_array_elements(p_lines) group by 1 having count(*) > 1
      union all
      select null::uuid, count(*)
      from jsonb_array_elements(p_lines) group by (value->>'order_index')::integer
      having count(*) > 1
    ) duplicates
  ) or exists (
    select 1 from (
      select (value->>'id')::uuid id, count(*)
      from jsonb_array_elements(p_scenes) group by 1 having count(*) > 1
      union all
      select null::uuid, count(*)
      from jsonb_array_elements(p_scenes) group by (value->>'sort_order')::integer
      having count(*) > 1
    ) duplicates
  ) then
    raise exception 'Script payload contains duplicate ids or ordering values';
  end if;
end;
$$;

-- The ids of lines and scenes a production has removed. They stay its own, so
-- that whoever undoes a cut can always save. Lines and scenes are told apart
-- because an id is only unique among its own kind.
create table if not exists public.removed_script_ids (
  id uuid not null,
  is_scene boolean not null,
  production_id uuid not null
    references public.productions(id) on delete cascade,
  primary key (id, is_scene)
);
create index if not exists idx_removed_script_ids_production
  on public.removed_script_ids (production_id);
alter table public.removed_script_ids enable row level security;
revoke all on table public.removed_script_ids from anon, authenticated;

-- An id belongs to one production. Call before writing and again afterwards:
-- another production may add a row with the same id in between.
create or replace function public.check_script_ownership(
  p_production_id uuid,
  p_lines jsonb,
  p_scenes jsonb
)
returns void
language plpgsql
set search_path = public
as $$
declare
  taken jsonb;
begin
  select jsonb_agg(id order by id) into taken
  from (
    select sl.id from public.script_lines sl
    join jsonb_array_elements(p_lines) payload
      on (payload->>'id')::uuid = sl.id
    where sl.production_id <> p_production_id
    union all
    select ss.id from public.script_scenes ss
    join jsonb_array_elements(p_scenes) payload
      on (payload->>'id')::uuid = ss.id
    where ss.production_id <> p_production_id
    union
    select removed.id from public.removed_script_ids removed
    join (
      select (value->>'id')::uuid as id, false as is_scene
      from jsonb_array_elements(p_lines)
      union all
      select (value->>'id')::uuid, true
      from jsonb_array_elements(p_scenes)
    ) payload using (id, is_scene)
    where removed.production_id <> p_production_id
  ) elsewhere;
  if taken is not null then
    raise exception 'Script payload contains ids owned by another production'
      using errcode = 'CC004', detail = taken::text;
  end if;
end;
$$;

-- Refuses to drop a line that has takes unless the caller named that line. For
-- named lines it removes the takes and queues their audio, as
-- delete_production does.
create or replace function public.release_recorded_lines(
  p_production_id uuid,
  p_removed_ids uuid[],
  p_allowed_ids uuid[],
  p_requested_by uuid
)
returns void
language plpgsql
set search_path = public
as $$
declare
  blocked jsonb;
begin
  select jsonb_agg(entry order by position) into blocked
  from (
    select sl.order_index as position, jsonb_build_object(
      'line_id', sl.id,
      'character', sl.character,
      'line_text', sl.line_text,
      'recorded_by', coalesce((
        select jsonb_agg(people.name order by people.name)
        from (
          select distinct coalesce(
            (select cm.display_name from public.cast_members cm
             where cm.production_id = p_production_id
               and cm.user_id = r.user_id
               and nullif(btrim(cm.display_name), '') is not null
             order by cm.created_at, cm.id limit 1),
            (select nullif(btrim(pr.display_name), '')
             from public.profiles pr where pr.id = r.user_id)
          ) as name
          from public.recordings r
          where r.production_id = p_production_id
            and lower(r.line_id) = sl.id::text
        ) people
        where people.name is not null
      ), '[]'::jsonb)
    ) as entry
    from public.script_lines sl
    where sl.production_id = p_production_id
      and sl.id = any (p_removed_ids)
      -- A NULL in the caller's list must not count as naming a line.
      and coalesce(sl.id = any (p_allowed_ids), false) = false
      and exists (
        select 1 from public.recordings r
        where r.production_id = p_production_id
          and lower(r.line_id) = sl.id::text
      )
    order by sl.order_index
    limit 50
  ) recorded;

  if blocked is not null then
    raise exception 'Recorded script lines cannot be removed'
      using errcode = 'CC002', detail = blocked::text;
  end if;

  with removed as (
    delete from public.recordings r
    where r.production_id = p_production_id
      and lower(r.line_id) = any (p_removed_ids::text[])
    returning r.line_id, coalesce(
      r.object_name,
      public.recording_object_name_from_url(r.audio_url)) as object_name
  )
  insert into public.recording_object_cleanup
    (production_id, line_id, requested_by, object_name)
  select distinct on (object.name)
    p_production_id, removed.line_id, p_requested_by, object.name
  from removed
  join storage.objects object
    on object.bucket_id = 'recordings' and object.name = removed.object_name
  where public.recording_object_production(object.name) = p_production_id
  order by object.name
  on conflict (requested_by, object_name) do update set
    production_id = excluded.production_id,
    line_id = excluded.line_id,
    claimed_at = null;
end;
$$;

-- Insert or update the given lines, leaving unchanged rows alone. Order values
-- must already be free (see the callers).
create or replace function public.write_script_lines(
  p_production_id uuid,
  p_lines jsonb
)
returns void
language sql
set search_path = public
as $$
  insert into public.script_lines
    (id, production_id, order_index, act, scene, line_number, character,
     line_text, line_type, stage_direction, multi_characters, updated_at)
  select
    (value->>'id')::uuid,
    p_production_id,
    (value->>'order_index')::integer,
    coalesce(value->>'act', ''),
    coalesce(value->>'scene', ''),
    (value->>'line_number')::integer,
    coalesce(value->>'character', ''),
    coalesce(value->>'line_text', ''),
    coalesce(value->>'line_type', 'dialogue'),
    coalesce(value->>'stage_direction', ''),
    value->'multi_characters',
    now()
  from jsonb_array_elements(p_lines)
  on conflict (id) do update set
    order_index = excluded.order_index,
    act = excluded.act,
    scene = excluded.scene,
    line_number = excluded.line_number,
    character = excluded.character,
    line_text = excluded.line_text,
    line_type = excluded.line_type,
    stage_direction = excluded.stage_direction,
    multi_characters = excluded.multi_characters,
    updated_at = excluded.updated_at
  where (script_lines.order_index, script_lines.act, script_lines.scene,
         script_lines.line_number, script_lines.character,
         script_lines.line_text, script_lines.line_type,
         script_lines.stage_direction, script_lines.multi_characters)
     is distinct from
        (excluded.order_index, excluded.act, excluded.scene,
         excluded.line_number, excluded.character,
         excluded.line_text, excluded.line_type,
         excluded.stage_direction, excluded.multi_characters);
$$;

create or replace function public.write_script_scenes(
  p_production_id uuid,
  p_scenes jsonb
)
returns void
language plpgsql
set search_path = public
as $$
declare
  scene_ids uuid[];
begin
  select coalesce(array_agg((value->>'id')::uuid), '{}') into scene_ids
  from jsonb_array_elements(p_scenes);

  with removed as (
    delete from public.script_scenes ss
    where ss.production_id = p_production_id
      and ss.id <> all (scene_ids)
    returning ss.id
  )
  insert into public.removed_script_ids (id, is_scene, production_id)
  select removed.id, true, p_production_id from removed
  on conflict do nothing;

  -- Free the order values first, so any reordering avoids the unique key.
  update public.script_scenes ss
  set sort_order = displaced.value
  from (
    select id, -row_number() over (order by id)::integer as value
    from public.script_scenes where production_id = p_production_id
  ) displaced
  where ss.id = displaced.id;

  insert into public.script_scenes
    (id, production_id, sort_order, scene_name, act, location, description,
     start_line_index, end_line_index, characters, updated_at)
  select
    (value->>'id')::uuid,
    p_production_id,
    (value->>'sort_order')::integer,
    coalesce(value->>'scene_name', ''),
    coalesce(value->>'act', ''),
    coalesce(value->>'location', ''),
    coalesce(value->>'description', ''),
    (value->>'start_line_index')::integer,
    (value->>'end_line_index')::integer,
    coalesce(value->>'characters', ''),
    now()
  from jsonb_array_elements(p_scenes)
  on conflict (id) do update set
    sort_order = excluded.sort_order,
    scene_name = excluded.scene_name,
    act = excluded.act,
    location = excluded.location,
    description = excluded.description,
    start_line_index = excluded.start_line_index,
    end_line_index = excluded.end_line_index,
    characters = excluded.characters,
    updated_at = excluded.updated_at;
end;
$$;

-- ── replace_script ──────────────────────────────────────────
drop function if exists public.replace_script(uuid, jsonb, jsonb);
create or replace function public.replace_script(
  p_production_id uuid,
  p_lines jsonb,
  p_scenes jsonb,
  p_base_revision uuid default null,
  p_remove_recorded uuid[] default '{}'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  revision uuid := gen_random_uuid();
  current_revision uuid;
  line_count integer;
  scene_count integer;
  line_ids uuid[];
  removed_ids uuid[];
begin
  if caller is null
     or not public.is_production_organizer(p_production_id, caller) then
    raise exception 'Only the production organizer may replace its script';
  end if;
  perform public.check_script_payload(p_production_id, p_lines, p_scenes);
  line_count := jsonb_array_length(p_lines);
  scene_count := jsonb_array_length(p_scenes);
  select coalesce(array_agg((value->>'id')::uuid), '{}') into line_ids
  from jsonb_array_elements(p_lines);

  perform public.lock_production_script(p_production_id, true);

  select p.script_revision into current_revision
  from public.productions p where p.id = p_production_id;
  if p_base_revision is not null
     and p_base_revision is distinct from current_revision then
    raise exception 'The script changed on another device'
      using errcode = 'CC001', detail = coalesce(current_revision::text, '');
  end if;
  perform public.check_script_ownership(p_production_id, p_lines, p_scenes);

  select coalesce(array_agg(sl.id), '{}') into removed_ids
  from public.script_lines sl
  where sl.production_id = p_production_id and sl.id <> all (line_ids);
  perform public.release_recorded_lines(
    p_production_id, removed_ids, p_remove_recorded, caller);

  delete from public.script_lines sl
  where sl.production_id = p_production_id and sl.id = any (removed_ids);
  insert into public.removed_script_ids (id, is_scene, production_id)
  select removed.id, false, p_production_id from unnest(removed_ids) removed(id)
  on conflict do nothing;

  -- When any order value moves, shift every current value out of the payload's
  -- nonnegative range so no reordering can hit the unique key halfway.
  if exists (
    select 1
    from public.script_lines sl
    join jsonb_array_elements(p_lines) payload
      on (payload->>'id')::uuid = sl.id
    where sl.production_id = p_production_id
      and sl.order_index <> (payload->>'order_index')::integer
  ) then
    update public.script_lines sl
    set order_index = displaced.value
    from (
      select id, -row_number() over (order by id)::integer as value
      from public.script_lines where production_id = p_production_id
    ) displaced
    where sl.id = displaced.id;
  end if;

  perform public.write_script_lines(p_production_id, p_lines);
  perform public.write_script_scenes(p_production_id, p_scenes);
  perform public.check_script_ownership(p_production_id, p_lines, p_scenes);

  update public.productions
  set script_revision = revision,
      script_line_count = line_count,
      script_scene_count = scene_count
  where id = p_production_id;

  return jsonb_build_object(
    'revision', revision,
    'line_count', line_count,
    'scene_count', scene_count
  );
end;
$$;

-- ── save_script_changes ─────────────────────────────────────
-- Applies only what changed since p_base_revision. The result must be exactly
-- p_line_count lines ordered 0..n-1; otherwise nothing is saved and the client
-- sends the whole script instead.
create or replace function public.save_script_changes(
  p_production_id uuid,
  p_base_revision uuid,
  p_upserts jsonb,
  p_deleted_ids uuid[],
  p_scenes jsonb,
  p_line_count integer,
  p_remove_recorded uuid[] default '{}'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  revision uuid := gen_random_uuid();
  current_revision uuid;
  scene_count integer;
  removed_ids uuid[];
  stored_count integer;
  first_order integer;
  last_order integer;
begin
  if caller is null
     or not public.is_production_organizer(p_production_id, caller) then
    raise exception 'Only the production organizer may change its script';
  end if;
  perform public.check_script_payload(p_production_id, p_upserts, p_scenes);
  scene_count := jsonb_array_length(p_scenes);

  perform public.lock_production_script(p_production_id, true);

  select p.script_revision into current_revision
  from public.productions p where p.id = p_production_id;
  if p_base_revision is null
     or p_base_revision is distinct from current_revision then
    raise exception 'The script changed on another device'
      using errcode = 'CC001', detail = coalesce(current_revision::text, '');
  end if;
  perform public.check_script_ownership(p_production_id, p_upserts, p_scenes);

  if exists (
    select 1 from jsonb_array_elements(p_upserts) payload
    where (payload->>'id')::uuid = any (coalesce(p_deleted_ids, '{}'))
  ) then
    raise exception 'The script changes do not add up'
      using errcode = 'CC003', detail = 'A line is both changed and deleted';
  end if;

  select coalesce(array_agg(sl.id), '{}') into removed_ids
  from public.script_lines sl
  where sl.production_id = p_production_id
    and sl.id = any (coalesce(p_deleted_ids, '{}'));
  perform public.release_recorded_lines(
    p_production_id, removed_ids, p_remove_recorded, caller);
  delete from public.script_lines sl
  where sl.production_id = p_production_id and sl.id = any (removed_ids);
  insert into public.removed_script_ids (id, is_scene, production_id)
  select removed.id, false, p_production_id from unnest(removed_ids) removed(id)
  on conflict do nothing;

  -- Only rows whose position moves need to step aside.
  update public.script_lines sl
  set order_index = displaced.value
  from (
    select moving.id, -row_number() over (order by moving.id)::integer as value
    from public.script_lines moving
    join jsonb_array_elements(p_upserts) payload
      on (payload->>'id')::uuid = moving.id
    where moving.production_id = p_production_id
      and moving.order_index <> (payload->>'order_index')::integer
  ) displaced
  where sl.id = displaced.id;

  begin
    perform public.write_script_lines(p_production_id, p_upserts);
  exception when unique_violation then
    raise exception 'The script changes do not add up'
      using errcode = 'CC003', detail = 'Two lines share a position';
  end;

  select count(*), min(sl.order_index), max(sl.order_index)
  into stored_count, first_order, last_order
  from public.script_lines sl where sl.production_id = p_production_id;
  -- Positions are unique, so the count and both ends prove 0..n-1.
  if stored_count is distinct from p_line_count
     or (stored_count > 0
         and (first_order <> 0 or last_order <> stored_count - 1)) then
    raise exception 'The script changes do not add up'
      using errcode = 'CC003',
            detail = format('Expected %s lines, found %s',
                            p_line_count, stored_count);
  end if;

  perform public.write_script_scenes(p_production_id, p_scenes);
  perform public.check_script_ownership(p_production_id, p_upserts, p_scenes);

  update public.productions
  set script_revision = revision,
      script_line_count = stored_count,
      script_scene_count = scene_count
  where id = p_production_id;

  return jsonb_build_object(
    'revision', revision,
    'line_count', stored_count,
    'scene_count', scene_count
  );
end;
$$;

-- Nothing subscribes to script_lines; publishing it only costs replication.
do $$
begin
  if exists (
    select 1
    from pg_publication_rel rel
    join pg_publication pub on pub.oid = rel.prpubid
    where pub.pubname = 'supabase_realtime'
      and rel.prrelid = 'public.script_lines'::regclass
  ) then
    alter publication supabase_realtime drop table public.script_lines;
  end if;
end;
$$;

-- ── Several parts per person ────────────────────────────────
-- One row per part. NULL and '' both mean "no part yet" (an organizer row has
-- NULL), so they must count as the same value.
create unique index if not exists idx_cast_members_unique_production_user_part
  on public.cast_members
    (production_id, user_id, (coalesce(character_name, '')))
  where user_id is not null;
drop index if exists public.idx_cast_members_unique_production_user;

create or replace function public.guard_cast_member_identity()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  other_role text;
begin
  if new.id is distinct from old.id
     or new.production_id is distinct from old.production_id then
    raise exception 'Cast membership identity and production are immutable';
  end if;

  if (new.user_id is distinct from old.user_id
      or new.role is distinct from old.role)
     and current_user not in ('postgres', 'service_role', 'supabase_admin') then
    raise exception 'Membership ownership and role changes require an authorized RPC';
  end if;

  -- Merging two characters played by one person renames one row onto the other.
  -- Fold them together; the unique key would otherwise reject the rename. RLS
  -- still applies to this delete.
  if new.user_id is not null
     and coalesce(new.character_name, '')
         is distinct from coalesce(old.character_name, '') then
    delete from public.cast_members other
    where other.production_id = new.production_id
      and other.user_id = new.user_id
      and other.id <> new.id
      and coalesce(other.character_name, '') = coalesce(new.character_name, '')
    returning other.role into other_role;
    if other_role = 'organizer' then
      new.role := 'organizer';
    end if;
  end if;
  return new;
end;
$$;

-- Serializes one person's membership changes in one production.
create or replace function public.lock_cast_membership(
  p_production_id uuid,
  p_user_id uuid
)
returns void
language sql
set search_path = public
as $$
  select pg_advisory_xact_lock(hashtextextended(
    'castcircle.member:' || p_production_id::text || p_user_id::text, 0));
$$;

-- Unchanged apart from require_account and, in the first one, the lock.
create or replace function public.check_join_rate_limit()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  recent integer;
begin
  if auth.uid() is null then
    raise exception 'Sign in to look up a join code';
  end if;
  perform public.require_account();
  -- One at a time per person, so that every attempt is counted.
  perform pg_advisory_xact_lock(hashtextextended('join:' || auth.uid(), 0));
  -- Opportunistic cleanup keeps the table tiny.
  delete from join_code_attempts
    where user_id = auth.uid() and attempted_at < now() - interval '1 hour';
  select count(*) into recent from join_code_attempts
    where user_id = auth.uid() and attempted_at > now() - interval '5 minutes';
  if recent >= 20 then
    raise exception 'Too many join-code attempts — try again in a few minutes';
  end if;
  insert into join_code_attempts (user_id) values (auth.uid());
end;
$$;

create or replace function public.fetch_cast_for_join(prod_id text, code text)
returns json
language plpgsql
security definer
stable
set search_path = public
as $$
declare
  result json;
  production_uuid uuid := prod_id::uuid;
  has_member_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Sign in to fetch a production roster';
  end if;
  perform public.require_account();
  has_member_access :=
    public.is_production_member(production_uuid, auth.uid())
    or public.is_production_organizer(production_uuid, auth.uid());
  if not has_member_access and not exists (
    select 1 from public.productions p
    where p.id = production_uuid and p.join_code = upper(code)
  ) then
    raise exception 'Invalid join code for this production';
  end if;

  if has_member_access then
    select coalesce(json_agg(json_build_object(
      'id', cm.id,
      'production_id', cm.production_id,
      'character_name', cm.character_name,
      'display_name', cm.display_name,
      'role', cm.role,
      'user_id', cm.user_id,
      'contact_info', cm.contact_info,
      'invited_at', cm.invited_at,
      'joined_at', cm.joined_at,
      'is_claimed', cm.user_id is not null
    ) order by cm.created_at, cm.id), '[]'::json)
    into result
    from public.cast_members cm
    where cm.production_id = production_uuid;
  else
    select coalesce(json_agg(json_build_object(
      'id', cm.id,
      'character_name', cm.character_name,
      'role', cm.role,
      'is_claimed', cm.user_id is not null
    ) order by cm.created_at, cm.id), '[]'::json)
    into result
    from public.cast_members cm
    where cm.production_id = production_uuid;
  end if;
  return result;
end;
$$;

create or replace function public.join_production(
  prod_id text,
  code text,
  char_name text default '',
  display_name text default ''
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  production_uuid uuid := prod_id::uuid;
  part text := coalesce(char_name, '');
  shown_name text := coalesce(display_name, '');
  member_id uuid;
begin
  if caller is null then
    raise exception 'Sign in to join a production';
  end if;
  perform public.require_account();
  if not exists (
    select 1 from public.productions p
    where p.id = production_uuid and p.join_code = upper(code)
  ) then
    raise exception 'Invalid join code for this production';
  end if;
  perform public.lock_cast_membership(production_uuid, caller);

  -- Asking for the same part again, or for no part when already a member,
  -- returns the row that is there.
  select cm.id into member_id
  from public.cast_members cm
  where cm.production_id = production_uuid
    and cm.user_id = caller
    and (part = '' or coalesce(cm.character_name, '') = part)
  order by (coalesce(cm.character_name, '') = part) desc,
           cm.created_at, cm.id
  limit 1;
  if member_id is not null then
    return json_build_object('id', member_id);
  end if;

  -- Someone who joined before choosing a part gets it on the same row. The
  -- organizer's own row is left alone.
  update public.cast_members cm
  set character_name = part,
      display_name = coalesce(nullif(btrim(shown_name), ''), cm.display_name)
  where cm.production_id = production_uuid
    and cm.user_id = caller
    and cm.role <> 'organizer'
    and coalesce(cm.character_name, '') = ''
  returning cm.id into member_id;

  if member_id is null then
    insert into public.cast_members
      (production_id, user_id, character_name, display_name, role, joined_at)
    values (production_uuid, caller, part, shown_name, 'actor', now())
    returning id into member_id;
  end if;
  return json_build_object('id', member_id);
end;
$$;

create or replace function public.claim_cast_invitation(member_id text, code text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  invitation_id uuid := member_id::uuid;
  invitation public.cast_members%rowtype;
  replaced public.cast_members%rowtype;
begin
  if caller is null then
    raise exception 'Sign in to claim an invitation';
  end if;
  perform public.require_account();

  select cm.* into invitation
  from public.cast_members cm
  where cm.id = invitation_id;
  if not found then
    return 'already_claimed';
  end if;
  if not exists (
    select 1 from public.productions p
    where p.id = invitation.production_id and p.join_code = upper(code)
  ) then
    return 'invalid_code';
  end if;

  perform public.lock_cast_membership(invitation.production_id, caller);
  select cm.* into invitation
  from public.cast_members cm
  where cm.id = invitation_id
  for update;
  if not found then
    return 'already_claimed';
  end if;
  if invitation.user_id = caller then
    return 'claimed';
  end if;
  if invitation.user_id is not null then
    return 'already_claimed';
  end if;

  -- Fold in a row the caller already has for this part, and the placeholder
  -- left by joining without choosing one. The invitation's id survives because
  -- the claiming device stores it.
  for replaced in
    delete from public.cast_members cm
    where cm.production_id = invitation.production_id
      and cm.user_id = caller
      and (
        coalesce(cm.character_name, '') = coalesce(invitation.character_name, '')
        or (coalesce(cm.character_name, '') = '' and cm.role <> 'organizer')
      )
    returning cm.*
  loop
    if replaced.role = 'organizer' then
      invitation.role := 'organizer';
    end if;
    invitation.display_name := coalesce(
      nullif(btrim(invitation.display_name), ''), replaced.display_name, '');
    invitation.contact_info :=
      coalesce(invitation.contact_info, replaced.contact_info);
    invitation.joined_at := least(invitation.joined_at, replaced.joined_at);
  end loop;

  update public.cast_members cm
  set user_id = caller,
      role = invitation.role,
      display_name = invitation.display_name,
      contact_info = invitation.contact_info,
      joined_at = coalesce(invitation.joined_at, now())
  where cm.id = invitation_id;
  return 'claimed';
end;
$$;

create or replace function public.create_cast_invitation(
  p_id uuid,
  p_production_id uuid,
  p_character_name text,
  p_display_name text,
  p_contact_info text,
  p_role text
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  invitation_id uuid := coalesce(p_id, gen_random_uuid());
  invitation_row public.cast_members%rowtype;
begin
  if auth.uid() is null
     or not public.is_production_organizer(p_production_id, auth.uid()) then
    raise exception 'Only the production organizer may create invitations';
  end if;

  insert into public.cast_members
    (id, production_id, character_name, display_name, contact_info, role,
     invited_at)
  values
    (invitation_id, p_production_id, p_character_name, p_display_name,
     p_contact_info, p_role, now())
  on conflict (id) do nothing;

  select cm.* into invitation_row
  from public.cast_members cm
  where cm.id = invitation_id;
  -- A lost reply can be retried after the actor has already claimed the row and
  -- edited their own name, so a claimed row in this production is success.
  if invitation_row.production_id is distinct from p_production_id
     or (invitation_row.user_id is null
         and (invitation_row.character_name is distinct from p_character_name
              or invitation_row.display_name is distinct from p_display_name
              or invitation_row.contact_info is distinct from p_contact_info
              or invitation_row.role is distinct from p_role)) then
    raise exception 'Invitation id is already in use with different values';
  end if;
  return row_to_json(invitation_row);
end;
$$;

create or replace function public.create_production(
  p_id uuid,
  p_title text,
  p_join_code text
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  production_uuid uuid := coalesce(p_id, gen_random_uuid());
  new_code text := upper(p_join_code);
  production_row public.productions%rowtype;
begin
  if caller is null then
    raise exception 'Sign in to create a production';
  end if;
  perform public.require_account();
  if nullif(btrim(p_title), '') is null or nullif(btrim(p_join_code), '') is null then
    raise exception 'Production title and join code are required';
  end if;
  -- Shares its limit with join-code lookups. A retry of one that exists is free.
  if not exists (
    select 1 from public.productions p where p.id = production_uuid
  ) then
    perform public.check_join_rate_limit();
    -- A code that is taken is replaced; clients read theirs from the reply.
    while exists (
      select 1 from public.productions p where p.join_code = new_code
    ) loop
      new_code := public.generate_join_code();
    end loop;
  end if;

  insert into public.productions
    (id, title, organizer_id, status, join_code)
  values
    (production_uuid, p_title, caller, 'draft', new_code)
  on conflict (id) do nothing;

  select p.* into production_row
  from public.productions p
  where p.id = production_uuid;
  if production_row.organizer_id is distinct from caller
     or production_row.title is distinct from p_title then
    raise exception 'Production id is already in use with different values';
  end if;

  -- The organizer may hold parts as well, so look for the organizer row rather
  -- than any row.
  perform public.lock_cast_membership(production_uuid, caller);
  if not exists (
    select 1 from public.cast_members cm
    where cm.production_id = production_uuid
      and cm.user_id = caller
      and cm.role = 'organizer'
  ) then
    insert into public.cast_members
      (production_id, user_id, role, joined_at)
    values
      (production_uuid, caller, 'organizer', now())
    on conflict (production_id, user_id, (coalesce(character_name, '')))
      where user_id is not null
    do update set role = 'organizer';
  end if;

  return json_build_object(
    'id', production_row.id,
    'title', production_row.title,
    'organizer_id', production_row.organizer_id,
    'status', production_row.status,
    'join_code', production_row.join_code,
    'created_at', production_row.created_at,
    'locale', production_row.locale
  );
end;
$$;

-- ── Every organizer is in the cast ──────────────────────────
-- Productions made directly, as the web page did until build 168, had no cast
-- row for their organizer, who then could not read the script back.
create or replace function public.add_production_organizer()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.cast_members (production_id, user_id, role, joined_at)
  values (new.id, new.organizer_id, 'organizer', now())
  on conflict do nothing;
  return null;
end;
$$;

drop trigger if exists add_production_organizer on public.productions;
create trigger add_production_organizer
after insert on public.productions
for each row execute function public.add_production_organizer();

insert into public.cast_members (production_id, user_id, role, joined_at)
select p.id, p.organizer_id, 'organizer', p.created_at
from public.productions p
where not exists (
  select 1 from public.cast_members cm
  where cm.production_id = p.id
    and cm.user_id = p.organizer_id
    and cm.role = 'organizer'
)
on conflict (production_id, user_id, (coalesce(character_name, '')))
  where user_id is not null
do update set role = 'organizer';

drop policy if exists "Members read script lines" on public.script_lines;
create policy "Members read script lines"
  on public.script_lines for select
  to authenticated
  using (
    public.is_production_member(production_id, auth.uid())
    or public.is_production_organizer(production_id, auth.uid())
  );

drop policy if exists "Cast members can read script scenes" on public.script_scenes;
create policy "Cast members can read script scenes"
  on public.script_scenes for select
  to authenticated
  using (
    public.is_production_member(production_id, auth.uid())
    or public.is_production_organizer(production_id, auth.uid())
  );

-- ── What clients may write directly ─────────────────────────
-- productions: a new one by title (web page until build 168), and the two
-- settings the app changes. Everything else goes through an RPC.
revoke insert, update on public.productions from anon, authenticated;
grant insert (title, organizer_id, status) on public.productions
  to authenticated;
grant update (voice_preset, locale) on public.productions to authenticated;

-- recordings: RPC only.
drop policy if exists "Members insert own recordings" on public.recordings;

-- ── Recording saves keep the newest take ────────────────────
-- A clock far in the future must not block every later take.
update public.recordings
set recorded_at = now()
where recorded_at > now() + interval '10 minutes';

create or replace function public.save_recording_metadata(
  p_production_id uuid,
  p_line_id text,
  p_user_id uuid,
  p_previous_audio_url text,
  p_previous_object_name text,
  p_audio_url text,
  p_object_name text,
  p_duration_ms integer,
  p_recorded_at timestamptz
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  previous public.recordings%rowtype;
  has_previous boolean;
  previous_object_name text;
  new_object_name text := p_object_name;
  new_recorded_at timestamptz := coalesce(p_recorded_at, now());
  queued_claimed_at timestamptz;
  superseded boolean := false;
  discarded_object_name text;
begin
  if auth.uid() is null or auth.uid() <> p_user_id
     or not public.is_production_member(p_production_id, auth.uid()) then
    raise exception 'Users may save only their own production recordings';
  end if;

  if new_object_name is null
     or public.recording_object_production(new_object_name)
        is distinct from p_production_id
     or not exists (
       select 1 from storage.objects object
       where object.bucket_id = 'recordings'
         and object.name = new_object_name
         and object.owner_id::text = p_user_id::text
     ) then
    raise exception 'Recording URL must identify the caller-owned uploaded object';
  end if;
  if new_recorded_at > now() + interval '10 minutes' then
    new_recorded_at := now();
  end if;

  -- Same order as the script writers: script lock first, then rows. The second
  -- lock makes two uploads of one line take turns even before a row exists.
  perform public.lock_production_script(p_production_id, false);
  perform pg_advisory_xact_lock(hashtextextended(
    'castcircle.recording:' || p_production_id::text || p_line_id
      || p_user_id::text, 0));

  -- Cancel a pending deletion when a stale device legitimately re-adopts this
  -- object. If cleanup has already been claimed, fail rather than racing an
  -- in-flight Storage DELETE.
  select cleanup.claimed_at into queued_claimed_at
  from public.recording_object_cleanup cleanup
  where cleanup.requested_by = p_user_id
    and cleanup.object_name = new_object_name
  for update;
  if found then
    if queued_claimed_at is not null then
      raise exception 'Recording object cleanup is already in progress';
    end if;
    delete from public.recording_object_cleanup cleanup
    where cleanup.requested_by = p_user_id
      and cleanup.object_name = new_object_name;
  end if;

  select r.* into previous
  from public.recordings r
  where r.production_id = p_production_id
    and r.line_id = p_line_id
    and r.user_id = p_user_id
  for update;
  has_previous := found;
  previous_object_name := coalesce(
    previous.object_name,
    case when previous.audio_url = p_previous_audio_url
         then p_previous_object_name end,
    public.recording_object_name_from_url(previous.audio_url));

  if has_previous and new_recorded_at < previous.recorded_at then
    if previous_object_name = new_object_name then
      return json_build_object('saved', true);
    end if;
    superseded := true;
    discarded_object_name := new_object_name;
  else
    insert into public.recordings
      (production_id, line_id, user_id, audio_url, object_name, duration_ms,
       recorded_at)
    values
      (p_production_id, p_line_id, p_user_id, p_audio_url, new_object_name,
       p_duration_ms, new_recorded_at)
    on conflict (production_id, line_id, user_id) do update set
      audio_url = excluded.audio_url,
      object_name = excluded.object_name,
      duration_ms = excluded.duration_ms,
      recorded_at = excluded.recorded_at;
    if previous_object_name is distinct from new_object_name then
      discarded_object_name := previous_object_name;
    end if;
  end if;

  if discarded_object_name is not null
     and public.recording_object_production(discarded_object_name) =
         p_production_id
     and exists (
       select 1 from storage.objects object
       where object.bucket_id = 'recordings'
         and object.name = discarded_object_name
         and object.owner_id::text = p_user_id::text
     ) then
    insert into public.recording_object_cleanup
      (production_id, line_id, requested_by, object_name)
    values
      (p_production_id, p_line_id, p_user_id, discarded_object_name)
    on conflict (requested_by, object_name) do update set
      production_id = excluded.production_id,
      line_id = excluded.line_id,
      claimed_at = null;
  end if;

  if superseded then
    return json_build_object('saved', false, 'superseded', true);
  end if;
  return json_build_object('saved', true);
end;
$$;

-- ── Queued audio can really be deleted ──────────────────────
-- Storage deletes with RETURNING, so a file its caller may not read is skipped
-- without an error. Deleting a production or leaving one takes away exactly
-- that read right, which left the audio behind. Let people read (and so
-- delete) their own files and the files they were given to clean up.
drop policy if exists "Members read recording objects" on storage.objects;
create policy "Members read recording objects"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'recordings'
    and (
      public.is_production_member(
        public.recording_object_production(name), auth.uid())
      or public.is_production_organizer(
        public.recording_object_production(name), auth.uid())
      or owner_id::text = auth.uid()::text
      or public.is_recording_cleanup_request(name, auth.uid())
    )
  );

-- Never forget a file that is still in Storage.
create or replace function public.complete_recording_cleanup(p_cleanup_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  removed_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Sign in to complete recording cleanup';
  end if;
  delete from public.recording_object_cleanup cleanup
  where cleanup.id = p_cleanup_id
    and cleanup.claimed_at is not null
    and (
      cleanup.requested_by = auth.uid()
      or public.is_production_organizer(cleanup.production_id, auth.uid())
    )
    and not exists (
      select 1 from storage.objects object
      where object.bucket_id = 'recordings'
        and object.name = cleanup.object_name
    )
  returning cleanup.id into removed_id;
  return removed_id is not null;
end;
$$;

-- ── Production deletion takes the script lock ───────────────
-- The lock keeps it from deadlocking with a script save now that saves no
-- longer lock whole tables.
create or replace function public.delete_production(p_production_id uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  owner_id uuid;
  recovering boolean;
begin
  if caller is null then
    raise exception 'Sign in to delete a production';
  end if;
  select p.organizer_id into owner_id
  from public.productions p
  where p.id = p_production_id;
  if owner_id = caller then
    perform public.lock_production_script(p_production_id, true);
  end if;
  select p.organizer_id into owner_id
  from public.productions p
  where p.id = p_production_id
  for update;

  if owner_id is not null and owner_id <> caller then
    raise exception 'Only the production organizer may delete it';
  end if;
  if owner_id = caller then
    -- Wait for earlier uploads and block new storage writes until membership
    -- and production rows are gone, so every committed object is scanned.
    lock table storage.objects in share row exclusive mode;
    insert into public.recording_object_cleanup
      (production_id, line_id, requested_by, object_name)
    select p_production_id, take.line_id, caller, object.name
    from storage.objects object
    left join (
      select r.object_name, min(r.line_id) as line_id
      from public.recordings r
      where r.production_id = p_production_id
      group by r.object_name
    ) take on take.object_name = object.name
    where object.bucket_id = 'recordings'
      and public.recording_object_production(object.name) = p_production_id
    on conflict (requested_by, object_name) do update set
      production_id = excluded.production_id,
      line_id = excluded.line_id,
      claimed_at = null;

    delete from public.productions p where p.id = p_production_id;
  end if;

  select exists (
    select 1 from public.recording_object_cleanup cleanup
    where cleanup.production_id = p_production_id
      and cleanup.requested_by = caller
  ) into recovering;
  -- False when it is already gone; owner_id is NULL then.
  return json_build_object(
    'deleted', coalesce(owner_id = caller, false) or recovering);
end;
$$;

-- ── Account deletion ────────────────────────────────────────
-- Supabase does not allow deleting storage.objects rows from SQL, so this runs
-- in steps the client can repeat after any failure:
--   1. prepare_account_deletion() removes the data and returns the audio files
--      that are still in Storage.
--   2. The client deletes those files through the Storage API and acknowledges
--      each with complete_recording_cleanup().
--   3. delete_account() removes the sign-in, or returns false while files or
--      data remain (repeat from step 1).
create or replace function public.account_deletion_impact()
returns jsonb
language plpgsql
security definer
stable
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Sign in to delete your account';
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'production_id', p.id,
      'title', p.title,
      'cast_count', (
        select count(distinct cm.user_id) from public.cast_members cm
        where cm.production_id = p.id
          and cm.user_id is not null
          and cm.user_id <> auth.uid()
      )
    ) order by p.created_at, p.id), '[]'::jsonb)
    from public.productions p
    where p.organizer_id = auth.uid()
  );
end;
$$;

create or replace function public.prepare_account_deletion()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  organized uuid;
  remaining jsonb;
begin
  if caller is null then
    raise exception 'Sign in to delete your account';
  end if;

  for organized in
    select p.id from public.productions p
    where p.organizer_id = caller order by p.id
  loop
    perform public.delete_production(organized);
    -- Private copies made when duplicate memberships were merged.
    delete from public.cast_members_duplicate_archive archived
    where archived.production_id = organized;
  end loop;

  delete from public.cast_members_duplicate_archive archived
  where archived.user_id = caller;
  delete from public.cast_members cm where cm.user_id = caller;
  delete from public.recordings r where r.user_id = caller;
  delete from public.debug_reports d where d.user_id = caller;

  -- Every remaining file this person uploaded, including takes whose row was
  -- never saved. Memberships are gone, so Storage accepts no new ones.
  insert into public.recording_object_cleanup
    (production_id, line_id, requested_by, object_name)
  select
    coalesce(public.recording_object_production(object.name),
             '00000000-0000-0000-0000-000000000000'::uuid),
    null, caller, object.name
  from storage.objects object
  where object.bucket_id = 'recordings'
    and object.owner_id::text = caller::text
  on conflict (requested_by, object_name) do nothing;

  -- Somebody else's file that a current take uses must never be handed out.
  -- Their own files go, whatever refers to them.
  delete from public.recording_object_cleanup cleanup
  where cleanup.requested_by = caller
    and exists (
      select 1 from public.recordings r
      where r.object_name = cleanup.object_name
    )
    and not exists (
      select 1 from storage.objects object
      where object.bucket_id = 'recordings'
        and object.name = cleanup.object_name
        and object.owner_id::text = caller::text
    );

  with claimed as (
    update public.recording_object_cleanup cleanup
    set claimed_at = now()
    where cleanup.requested_by = caller
    returning cleanup.id, cleanup.object_name, cleanup.created_at
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', claimed.id,
    'object_name', claimed.object_name
  ) order by claimed.created_at, claimed.id), '[]'::jsonb)
  into remaining
  from claimed;
  return remaining;
end;
$$;

create or replace function public.delete_account()
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
begin
  if caller is null then
    raise exception 'Sign in to delete your account';
  end if;
  if exists (
       select 1 from public.recording_object_cleanup cleanup
       where cleanup.requested_by = caller)
     or exists (
       select 1 from storage.objects object
       where object.bucket_id = 'recordings'
         and object.owner_id::text = caller::text)
     or exists (
       select 1 from public.productions p where p.organizer_id = caller)
     or exists (
       select 1 from public.cast_members cm where cm.user_id = caller)
     or exists (
       select 1 from public.recordings r where r.user_id = caller) then
    return false;
  end if;

  delete from public.debug_reports d where d.user_id = caller;
  delete from public.join_code_attempts a where a.user_id = caller;
  -- profiles, sessions and identities go with it (ON DELETE CASCADE). No row
  -- here means an earlier call succeeded and its reply was lost.
  delete from auth.users u where u.id = caller;
  return true;
end;
$$;

-- ── Execute rights ──────────────────────────────────────────
-- Supabase grants new functions to anon and authenticated by default. Take
-- that away everywhere, then grant only the entry points. The helpers run
-- inside those entry points with the owner's rights.
do $$
declare
  fn regprocedure;
begin
  for fn in
    select p.oid::regprocedure
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'check_join_rate_limit',  -- only called by the join-code lookup
        'require_account',
        'lock_production_script',
        'lock_cast_membership',
        'recording_object_name_from_url',
        'check_script_payload',
        'check_script_ownership',
        'release_recorded_lines',
        'write_script_lines',
        'write_script_scenes',
        'enforce_recording_line_reference',
        'add_production_organizer',
        'replace_script',
        'save_script_changes',
        'fetch_cast_for_join',
        'join_production',
        'claim_cast_invitation',
        'create_cast_invitation',
        'create_production',
        'save_recording_metadata',
        'complete_recording_cleanup',
        'delete_production',
        'account_deletion_impact',
        'prepare_account_deletion',
        'delete_account'
      )
  loop
    execute format('revoke all on function %s from public, anon, authenticated',
                   fn);
  end loop;
end;
$$;

grant execute on function public.replace_script(uuid, jsonb, jsonb, uuid, uuid[])
  to authenticated;
grant execute on function public.save_script_changes(
  uuid, uuid, jsonb, uuid[], jsonb, integer, uuid[]
) to authenticated;
grant execute on function public.fetch_cast_for_join(text, text)
  to authenticated;
grant execute on function public.join_production(text, text, text, text)
  to authenticated;
grant execute on function public.claim_cast_invitation(text, text)
  to authenticated;
grant execute on function public.create_cast_invitation(
  uuid, uuid, text, text, text, text
) to authenticated;
grant execute on function public.create_production(uuid, text, text)
  to authenticated;
grant execute on function public.save_recording_metadata(
  uuid, text, uuid, text, text, text, text, integer, timestamptz
) to authenticated;
grant execute on function public.complete_recording_cleanup(uuid)
  to authenticated;
grant execute on function public.delete_production(uuid) to authenticated;
grant execute on function public.account_deletion_impact() to authenticated;
grant execute on function public.prepare_account_deletion() to authenticated;
grant execute on function public.delete_account() to authenticated;

commit;

-- PostgREST caches function signatures.
notify pgrst, 'reload schema';
