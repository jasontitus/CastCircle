-- Assertions and fixtures. Every failed assertion raises, and the runner uses
-- ON_ERROR_STOP, so a failure is a non-zero exit and never only a printed line.
create schema t;
grant usage on schema t to public;

-- People: d = director, a and b = actors, x = signed in but not a member.
create function t.d() returns uuid language sql immutable as $$ select '00000000-0000-4000-8000-00000000000d'::uuid $$;
create function t.a() returns uuid language sql immutable as $$ select '00000000-0000-4000-8000-00000000000a'::uuid $$;
create function t.b() returns uuid language sql immutable as $$ select '00000000-0000-4000-8000-00000000000b'::uuid $$;
create function t.x() returns uuid language sql immutable as $$ select '00000000-0000-4000-8000-0000000000ff'::uuid $$;
-- Productions: p1 and p2 belong to d.
create function t.p1() returns uuid language sql immutable as $$ select '11111111-1111-4111-8111-111111111111'::uuid $$;
create function t.p2() returns uuid language sql immutable as $$ select '22222222-2222-4222-8222-222222222222'::uuid $$;
create function t.line(production uuid, n integer) returns uuid language sql immutable as
  $$ select (left(production::text, 24) || lpad(n::text, 12, '0'))::uuid $$;
create function t.scene(production uuid, n integer) returns uuid language sql immutable as
  $$ select (left(production::text, 24) || 'f' || lpad(n::text, 11, '0'))::uuid $$;

create function t.sign_in(who uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.sub', who::text, false);
  perform set_config('role', 'authenticated', false);
end $$;
create function t.sign_out() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.sub', '', false);
  perform set_config('role', 'anon', false);
end $$;
-- Back to the test runner, which sees every row.
create function t.admin() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.sub', '', false);
  perform set_config('role', 'none', false);
end $$;

create function t.eq(label text, actual anyelement, expected anyelement) returns void
language plpgsql as $$
begin
  if actual is distinct from expected then
    raise exception 'ASSERTION FAILED: % — expected %, got %', label, expected, actual;
  end if;
end $$;
create function t.ok(label text, value boolean) returns void language plpgsql as $$
begin
  if value is not true then raise exception 'ASSERTION FAILED: %', label; end if;
end $$;
-- Runs a statement that must fail with this SQLSTATE and message (LIKE), and
-- returns the error detail.
create function t.fails(label text, statement text, state text, message text default '%')
returns text language plpgsql as $$
declare got_state text; got_message text; got_detail text;
begin
  begin
    execute statement;
  exception when others then
    get stacked diagnostics got_state = returned_sqlstate,
      got_message = message_text, got_detail = pg_exception_detail;
    if got_state <> state or got_message not like message then
      raise exception 'ASSERTION FAILED: % — expected % "%", got % "%"',
        label, state, message, got_state, got_message;
    end if;
    return got_detail;
  end;
  raise exception 'ASSERTION FAILED: % — the statement succeeded', label;
end $$;

-- n lines in two scenes, in the shape the app sends.
create function t.lines(production uuid, n integer) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', t.line(production, i), 'production_id', production,
    'order_index', i - 1, 'act', 'ACT I',
    'scene', case when i <= n / 2 then 'SCENE 1' else 'SCENE 2' end,
    'line_number', i, 'character', case when i % 2 = 1 then 'HAMLET' else 'GHOST' end,
    'line_text', 'line ' || i, 'line_type', 'dialogue', 'stage_direction', '',
    'multi_characters', case when i = 2 then '["GHOST","HORATIO"]'::jsonb else 'null'::jsonb end
  ) order by i), '[]') from generate_series(1, n) i $$;
create function t.scenes(production uuid, n integer) returns jsonb language sql stable as $$
  select jsonb_build_array(
    jsonb_build_object('id', t.scene(production, 1), 'production_id', production,
      'sort_order', 0, 'scene_name', 'SCENE 1', 'act', 'ACT I', 'location', 'Elsinore',
      'description', 'The watch', 'start_line_index', 0, 'end_line_index', n / 2 - 1,
      'characters', 'HAMLET,GHOST'),
    jsonb_build_object('id', t.scene(production, 2), 'production_id', production,
      'sort_order', 1, 'scene_name', 'SCENE 2', 'act', 'ACT I', 'location', '',
      'description', '', 'start_line_index', n / 2, 'end_line_index', n - 1,
      'characters', 'HAMLET,GHOST')) $$;
-- One line of t.lines with some fields replaced.
create function t.edit(production uuid, n integer, changes jsonb) returns jsonb language sql stable as
  $$ select (t.lines(production, greatest(n, 1)) -> (n - 1)) || changes $$;
create function t.script(production uuid) returns text language sql security definer as $$
  select string_agg(order_index || ':' || line_text, ' ' order by order_index)
  from public.script_lines where production_id = production $$;
create function t.revision(production uuid) returns uuid language sql security definer as
  $$ select script_revision from public.productions where id = production $$;

-- What the Storage API does: an insert, and a delete with RETURNING, both under
-- the caller's row-level security.
create function t.upload(object_name text) returns void language sql as $$
  insert into storage.objects(bucket_id, name, owner_id)
  values ('recordings', object_name, auth.uid()::text) $$;
create function t.storage_remove(object_name text) returns integer language plpgsql as $$
declare removed integer;
begin
  perform set_config('storage.allow_delete_query', 'true', true);
  with gone as (
    delete from storage.objects o
    where o.bucket_id = 'recordings' and o.name = object_name returning o.id)
  select count(*) into removed from gone;
  perform set_config('storage.allow_delete_query', '', true);
  return removed;
end $$;
create function t.object(production uuid, n integer, take text) returns text language sql immutable as
  $$ select production || '/lines/' || t.line(production, n) || '/' || take || '.m4a' $$;
-- Upload and register a take exactly as an installed build does.
create function t.record(production uuid, n integer, take text, at timestamptz) returns json language plpgsql as $$
begin
  perform t.upload(t.object(production, n, take));
  return public.save_recording_metadata(
    p_production_id => production, p_line_id => t.line(production, n)::text,
    p_user_id => auth.uid(), p_previous_audio_url => null, p_previous_object_name => null,
    p_audio_url => 'https://x/storage/v1/object/public/recordings/' || t.object(production, n, take),
    p_object_name => t.object(production, n, take), p_duration_ms => 1000, p_recorded_at => at);
end $$;
-- The client's cleanup loop. Returns the number of files removed.
create function t.clean(entries json) returns integer language plpgsql as $$
declare entry json; total integer := 0;
begin
  for entry in select value from json_array_elements(entries) loop
    total := total + t.storage_remove(entry->>'object_name');
    perform t.ok('cleanup acknowledged', public.complete_recording_cleanup((entry->>'id')::uuid));
  end loop;
  return total;
end $$;
create function t.objects(filter text default '%') returns bigint language sql security definer as
  $$ select count(*) from storage.objects where name like filter $$;

insert into auth.users(id, email, raw_user_meta_data) values
  (t.d(), 'director@test', '{"display_name":"Dee"}'), (t.a(), 'ann@test', null),
  (t.b(), 'raj@test', null), (t.x(), 'stranger@test', null);
