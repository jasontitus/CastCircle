-- R15 and F15: the newest take wins, and nothing is left behind in Storage.
create function t.current_take() returns text language sql security definer as
  $$ select substring(object_name from '[^/]+$') from public.recordings where user_id = t.a() and line_id = t.line(t.p1(), 1)::text $$;
create function t.queued() returns text language sql security definer as
  $$ select string_agg(substring(object_name from '[^/]+$'), ',' order by object_name) from public.recording_object_cleanup $$;

select t.sign_in(t.a());
select t.eq('take 2', t.record(t.p1(), 1, 'take2', '2026-12-02')::text, '{"saved" : true}');
select t.eq('take 1 arrives late', t.record(t.p1(), 1, 'take1', '2026-12-01')::jsonb, '{"saved":false,"superseded":true}'::jsonb);
select t.eq('take 2 still plays', t.current_take(), 'take2.m4a');
select t.eq('take 1 is queued', t.queued(), 'take1.m4a');
select t.eq('and removed', t.clean(claim_recording_cleanup(t.p1(), t.a())), 1);

-- No previous url or object from the client (F15).
select t.record(t.p1(), 1, 'take3', '2026-12-03');
select t.eq('take 3 plays', t.current_take(), 'take3.m4a');
select t.eq('take 2 is queued without the client naming it', t.queued(), 'take2.m4a');
select t.clean(claim_recording_cleanup(t.p1(), t.a()));
-- The same save again, and an older time for the same file.
select t.admin();
create function t.resave(at timestamptz) returns jsonb language sql as $$ select save_recording_metadata(
  t.p1(), t.line(t.p1(), 1)::text, t.a(), null, null, 'https://x/storage/v1/object/public/recordings/' || t.object(t.p1(), 1, 'take3'),
  t.object(t.p1(), 1, 'take3'), 1000, at)::jsonb $$;
select t.sign_in(t.a());
select t.eq('retry', t.resave('2026-12-03'), '{"saved":true}'::jsonb);
select t.eq('retry with an older time', t.resave('2026-12-01'), '{"saved":true}'::jsonb);
select t.eq('the current file is never queued', t.queued(), null);

-- A clock years ahead must not block later takes.
select t.record(t.p1(), 1, 'future', now() + interval '3 years');
select t.ok('time limited to now', (select recorded_at <= now() from recordings where user_id = t.a()));
select t.eq('next take', t.record(t.p1(), 1, 'after', now() + interval '1 minute')->>'saved', 'true');
select t.eq('next take plays', t.current_take(), 'after.m4a');

-- A row from before object_name existed: the file is found from its URL.
select t.upload(t.p1() || '/ÉMILE O’BRIEN/old take.m4a');
select t.admin();
update recordings set object_name = null, recorded_at = '2026-01-01',
  audio_url = 'https://x/storage/v1/object/public/recordings/' || t.p1() || '/%C3%89MILE%20O%E2%80%99BRIEN/old%20take.m4a?t=1'
  where user_id = t.a();
delete from recording_object_cleanup;
select t.sign_in(t.a());
select t.record(t.p1(), 1, 'newer', '2026-12-04');
select t.eq('old-style file queued', t.queued(), 'old take.m4a');

-- Who may save.
select t.fails('for someone else', $$select save_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.b(), null, null, 'u', t.object(t.p1(), 1, 'newer'), 1, now())$$, 'P0001', 'Users may save only%');
select t.fails('line that does not exist', $$select t.record(t.p1(), 99, 'x', now())$$, 'P0001', '%must reference a script line%');
select t.fails('file in another production', $$select save_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.a(), null, null, 'u', 'nonsense', 1, now())$$, 'P0001', 'Recording URL must identify%');
select t.sign_in(t.b());
select t.fails('someone else''s file', $$select save_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.b(), null, null, 'u', t.object(t.p1(), 1, 'newer'), 1, now())$$, 'P0001', 'Recording URL must identify%');
select t.sign_in(t.x());
select t.fails('stranger', $$select save_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.x(), null, null, 'u', 'u', 1, now())$$, 'P0001', 'Users may save only%');
select t.fails('stranger upload', $$select t.upload(t.object(t.p1(), 1, 'x'))$$, '42501');

-- An acknowledgement cannot drop a file that is still there.
select t.sign_in(t.a());
select claim_recording_cleanup(t.p1(), t.a())->0->>'id' as pending \gset
select t.eq('not removed yet', complete_recording_cleanup(:'pending'), false);
-- After leaving, people can still remove what they queued.
delete from cast_members where user_id = t.a() and production_id = t.p1();
select t.eq('only their own files are left to see', (select array_agg(distinct owner_id) from storage.objects), array[t.a()::text]);
select t.eq('also one that is not queued', (select count(*) from storage.objects where name = t.object(t.p1(), 1, 'newer')), 1::bigint);
select t.eq('cleanup after leaving', t.clean(claim_recording_cleanup(t.p1(), t.a())), 1);
-- Deleting your own take, as the app and web editor do it.
select t.sign_in(t.b());
select t.record(t.p1(), 1, 'raj', '2026-12-01');
select t.sign_in(t.d());
select t.fails('not somebody else''s', $$select delete_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.b(), 'u', 'o')$$, 'P0001', '%only their own%');
select t.eq('own id, no such take', delete_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.d(),
  'https://x/storage/v1/object/public/recordings/' || t.object(t.p1(), 1, 'raj'), t.object(t.p1(), 1, 'raj'))->>'deleted', 'false');
select t.sign_in(t.b());
select t.eq('own take', delete_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.b(),
  'https://x/storage/v1/object/public/recordings/' || t.object(t.p1(), 1, 'raj'), t.object(t.p1(), 1, 'raj'))->>'deleted', 'true');
select t.eq('own file', t.clean(claim_recording_cleanup(t.p1(), t.b())), 1);

-- Deleting a production leaves no audio behind.
select t.record(t.p1(), 2, 'raj2', '2026-12-01');
select t.sign_in(t.d());
select t.eq('production deleted', delete_production(t.p1())->>'deleted', 'true');
select t.ok('castmates'' files removed too', t.clean(claim_recording_cleanup(t.p1(), t.d())) >= 1);
select t.eq('nothing left', t.objects(t.p1() || '%'), 0::bigint);
-- The reply was lost, or another device deleted it: say "gone", not nothing.
select t.eq('deleting again', delete_production(t.p1())::jsonb, '{"deleted":false}');
select t.eq('never existed', delete_production(t.x())::jsonb, '{"deleted":false}');
select t.sign_in(t.b());
select t.fails('not mine', $$select delete_production(t.p2())$$, 'P0001', 'Only the production organizer%');

-- A long-running production with 10,000 takes.
select t.admin();
set session_replication_role = replica;
insert into script_lines(id, production_id, order_index) select t.line(t.p2(), n), t.p2(), n - 1 from generate_series(7, 5000) n;
insert into recordings(production_id, line_id, user_id, audio_url, object_name)
  select t.p2(), t.line(t.p2(), n)::text, who, 'u', t.object(t.p2(), n, who::text) from generate_series(1, 5000) n, unnest(array[t.a(), t.b()]) who;
insert into storage.objects(bucket_id, name, owner_id) select 'recordings', object_name, user_id::text from recordings where production_id = t.p2();
set session_replication_role = origin;
analyze;
select t.sign_in(t.d());
set statement_timeout = '3s';
select t.eq('deleted in time', delete_production(t.p2())->>'deleted', 'true');
reset statement_timeout;
select t.admin();
select t.eq('every file queued with its line', (select count(*) from recording_object_cleanup
  where production_id = t.p2() and object_name like '%/' || line_id || '/%'), 10000::bigint);
