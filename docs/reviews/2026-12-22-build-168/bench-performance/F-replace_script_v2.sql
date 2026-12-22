create or replace function public.replace_script_v2(
  p_production_id uuid,
  p_lines jsonb,
  p_scenes jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  item jsonb;
  revision uuid := gen_random_uuid();
  line_count integer;
  scene_count integer;
  line_ids uuid[];
  scene_ids uuid[];
begin
  if auth.uid() is null
     or not public.is_production_organizer(p_production_id, auth.uid()) then
    raise exception 'Only the production organizer may replace its script';
  end if;
  if jsonb_typeof(p_lines) <> 'array' or jsonb_typeof(p_scenes) <> 'array' then
    raise exception 'Script lines and scenes must be JSON arrays';
  end if;

  line_count := jsonb_array_length(p_lines);
  scene_count := jsonb_array_length(p_scenes);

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

  select coalesce(array_agg((value->>'id')::uuid), '{}') into line_ids
    from jsonb_array_elements(p_lines);
  select coalesce(array_agg((value->>'id')::uuid), '{}') into scene_ids
    from jsonb_array_elements(p_scenes);

  -- Serialize against recording uploads and other replacements between the
  -- reference check and adoption of the new revision.
  lock table public.script_lines in share row exclusive mode;
  lock table public.script_scenes in share row exclusive mode;
  lock table public.recordings in share row exclusive mode;

  if exists (
    select 1 from public.script_lines sl
    join jsonb_array_elements(p_lines) payload
      on (payload->>'id')::uuid = sl.id
    where sl.production_id <> p_production_id
  ) or exists (
    select 1 from public.script_scenes ss
    join jsonb_array_elements(p_scenes) payload
      on (payload->>'id')::uuid = ss.id
    where ss.production_id <> p_production_id
  ) then
    raise exception 'Script payload contains ids owned by another production';
  end if;

  if exists (
    select 1
    from public.script_lines sl
    join public.recordings r
      on r.production_id = sl.production_id
     and lower(r.line_id) = sl.id::text
    where sl.production_id = p_production_id
      and sl.id <> all (line_ids)
  ) then
    raise exception 'Recorded script lines cannot be removed';
  end if;

  -- Move current ordering values out of the nonnegative payload range so
  -- arbitrary reorderings cannot transiently violate the unique constraints.
  update public.script_lines sl
  set order_index = displaced.value
  from (
    select id, -row_number() over (order by id)::integer as value
    from public.script_lines where production_id = p_production_id
  ) displaced
  where sl.id = displaced.id
    and exists (
      select 1 from jsonb_array_elements(p_lines) p
      full join (select id, order_index from public.script_lines
                 where production_id = p_production_id) cur
        on cur.id = (p.value->>'id')::uuid
      where cur.order_index is distinct from (p.value->>'order_index')::integer);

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
  where (script_lines.order_index, script_lines.act, script_lines.scene, script_lines.line_number,
         script_lines.character, script_lines.line_text, script_lines.line_type,
         script_lines.stage_direction, script_lines.multi_characters)
     is distinct from
        (excluded.order_index, excluded.act, excluded.scene, excluded.line_number,
         excluded.character, excluded.line_text, excluded.line_type,
         excluded.stage_direction, excluded.multi_characters);

  delete from public.script_lines sl
  where sl.production_id = p_production_id
    and sl.id <> all (line_ids);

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

  delete from public.script_scenes ss
  where ss.production_id = p_production_id
    and ss.id <> all (scene_ids);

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
