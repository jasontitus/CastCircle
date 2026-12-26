-- Who may call what. Compares the complete list, so a new function that is
-- left open to everyone fails here.
create function t.callable(who text) returns text[] language sql security definer as $$
  select array_agg(p.proname::text order by p.proname)
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prorettype <> 'trigger'::regtype
    and has_function_privilege(who, p.oid, 'execute') $$;
select t.eq('anon', t.callable('anon'),
  array['generate_join_code', 'is_production_member', 'is_production_organizer', 'recording_object_production']);
select t.eq('authenticated', t.callable('authenticated'), array[
  'account_deletion_impact', 'change_join_code', 'claim_cast_invitation', 'claim_recording_cleanup', 'complete_recording_cleanup',
  'create_cast_invitation', 'create_production', 'delete_account', 'delete_production', 'delete_recording_metadata',
  'fetch_cast_for_join', 'generate_join_code', 'is_production_member', 'is_production_organizer', 'is_recording_cleanup_request',
  'join_production', 'lookup_production_by_join_code', 'prepare_account_deletion', 'queue_recording_cleanup',
  'recording_object_production', 'remove_cast_member', 'replace_script', 'save_recording_metadata', 'save_script_changes']);
select t.eq('one signature each, or PostgREST calls it ambiguous',
  (select array_agg(proname::text) from (select proname from pg_proc where pronamespace = 'public'::regnamespace group by 1 having count(*) > 1) x), null);
select t.eq('every definer function pins its search_path',
  (select array_agg(proname::text) from pg_proc where pronamespace = 'public'::regnamespace and prosecdef
     and proname <> 'handle_new_user' and not coalesce(proconfig::text, '') like '%search_path=public%'), null);

-- Something to find: a take with its audio, in a production Raj is also in.
select t.sign_in(t.a());
select t.record(t.p1(), 3, 'private', '2026-12-01');
select t.sign_in(t.b());
select t.eq('a castmate sees the take and its audio', (select count(*) from recordings) + (select count(*) from storage.objects), 2::bigint);

-- Signed out.
select t.sign_out();
select t.fails('anon: ' || call, 'select ' || call, '42501') from unnest(array[
  $$replace_script(t.p1(), '[]', '[]')$$, $$save_script_changes(t.p1(), null, '[]', '{}', '[]', 0)$$,
  $$account_deletion_impact()$$, $$prepare_account_deletion()$$, $$delete_account()$$, $$delete_production(t.p1())$$,
  $$join_production(t.p1()::text, 'ABCDEF')$$, $$claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF')$$,
  $$create_cast_invitation(null, t.p1(), 'X', '', null, 'actor')$$, $$create_production(null, 'x', 'x')$$]) call;
select t.eq('anon reads nothing', (select count(*) from productions) + (select count(*) from script_lines)
  + (select count(*) from script_scenes) + (select count(*) from cast_members) + (select count(*) from recordings)
  + (select count(*) from storage.objects), 0::bigint);
select t.fails('anon upload', $$select t.upload(t.object(t.p1(), 1, 'anon'))$$, '42501');

-- A member who is not the organizer, then a stranger.
select t.admin();
create function t.not_organizer() returns void language plpgsql as $$
declare call text;
begin
  foreach call in array array[
    $q$replace_script(t.p1(), '[]', '[]')$q$,
    $q$replace_script(t.p1(), '[]', '[]', null, array[t.line(t.p1(), 1)])$q$,
    $q$save_script_changes(t.p1(), t.revision(t.p1()), '[]', '{}', '[]', 6)$q$,
    $q$create_cast_invitation(null, t.p1(), 'X', '', null, 'organizer')$q$,
    $q$delete_production(t.p1())$q$] loop
    perform t.fails(call, 'select ' || call, 'P0001', 'Only the production organizer%');
  end loop;
  perform t.fails('helper', $q$select release_recorded_lines(t.p1(), '{}', '{}', auth.uid())$q$, '42501');
  perform t.fails('helper', $q$select write_script_lines(t.p1(), '[]')$q$, '42501');
  perform t.fails('direct line insert', $q$insert into script_lines(production_id, order_index) values (t.p1(), 99)$q$, '42501');
  perform t.fails('direct take', $q$insert into recordings(production_id, line_id, user_id, audio_url)
    values (t.p1(), t.line(t.p1(), 2)::text, auth.uid(), 'u')$q$, '42501');
  -- Without a policy these find no rows, and report no error.
  update script_lines set line_text = 'hacked';
  delete from script_lines;
  update recordings set audio_url = 'hacked';
  delete from recordings;
  update productions set locale = 'hacked';
  delete from productions;
  perform t.eq('cannot remove a castmate''s audio', t.storage_remove(t.object(t.p1(), 3, 'private')), 0);
end $$;
select t.admin();
select t.script(t.p1()) as before \gset
select t.sign_in(t.b());
select t.not_organizer();
select t.sign_in(t.x());
select t.not_organizer();
select t.eq('a stranger reads nothing', (select count(*) from productions) + (select count(*) from script_lines)
  + (select count(*) from script_scenes) + (select count(*) from cast_members) + (select count(*) from recordings)
  + (select count(*) from storage.objects), 0::bigint);
select t.eq('a stranger has nothing to delete', prepare_account_deletion(), '[]'::jsonb);
select t.eq('a stranger deletes only their own account', delete_account(), true);
select t.admin();
select t.eq('script untouched', t.script(t.p1()), :'before');
select t.eq('productions untouched', (select count(*) from productions where locale = 'en-US'), 2::bigint);
select t.eq('take untouched', (select count(*) from recordings where audio_url <> 'hacked'), 1::bigint);
select t.eq('everyone else is still here', (select count(*) from auth.users), 3::bigint);

-- Someone else's cleanup work.
select t.sign_in(t.b());
select t.record(t.p1(), 1, 'one', '2026-12-01');
select t.record(t.p1(), 1, 'two', '2026-12-02');
select claim_recording_cleanup(t.p1(), t.b())->0->>'id' as job \gset
select t.sign_in(t.a());
select t.eq('cannot claim', claim_recording_cleanup(t.p1(), t.b())::text, '[]');
select t.eq('cannot acknowledge', complete_recording_cleanup(:'job'), false);
select t.eq('cannot delete the file', t.storage_remove(t.object(t.p1(), 1, 'one')), 0);
select t.fails('cannot read the queue', 'select * from recording_object_cleanup', '42501');

-- What clients write to productions directly. Everything else goes through an RPC.
select t.sign_in(t.d());
update productions set voice_preset = 'victorian_english' where id = t.p1() returning t.eq('build 168: voice', id, t.p1());
update productions set locale = 'en-GB' where id = t.p1() returning t.eq('build 168: dialect', id, t.p1());
select t.eq('both are saved', (select array[voice_preset, locale] from productions where id = t.p1()), array['victorian_english', 'en-GB']);
select t.fails('choosing a code', $$insert into productions(title, organizer_id, join_code) values ('x', t.d(), 'NEWNEW')$$, '42501');
select t.fails('changing a code', $$update productions set join_code = 'NEWNEW' where id = t.p1()$$, '42501');
select t.fails('changing the revision', $$update productions set script_revision = null where id = t.p1()$$, '42501');
select t.fails('for someone else', $$insert into productions(title, organizer_id, status) values ('x', t.a(), 'draft')$$, '42501');
-- A code that is taken is replaced, and a retry gets the same answer.
select create_production('77777777-7777-4777-8777-777777777777', 'Same code', 'ABCDEF')::jsonb as created \gset
select t.ok('another code', :'created'::jsonb->>'join_code' ~ '^[A-Z2-9]{6}$' and :'created'::jsonb->>'join_code' <> 'ABCDEF');
select t.eq('retry', create_production('77777777-7777-4777-8777-777777777777', 'Same code', 'ABCDEF')::jsonb, :'created'::jsonb);
select t.fails('other title', $$select create_production('77777777-7777-4777-8777-777777777777', 'Else', 'ABCDEF')$$, 'P0001', '%different values%');
-- New productions and code lookups share one limit; retrying an existing one is free.
select t.sign_in(t.b());
select create_production(t.scene(t.p1(), n), 'Play ' || n, 'RAJ' || n) from generate_series(1, 20) n;
select t.fails('too many', $$select create_production(null, 'One more', 'RAJ21')$$, 'P0001', 'Too many join-code attempts%');
select t.eq('a retry still answers', create_production(t.scene(t.p1(), 1), 'Play 1', 'RAJ1')->>'title', 'Play 1');
-- Acknowledging someone else's cleanup, once the file is gone.
select t.sign_in(t.b());
select t.storage_remove(t.object(t.p1(), 1, 'one'));
select t.sign_in(t.a());
select t.eq('still not theirs to acknowledge', complete_recording_cleanup(:'job'), false);
select t.sign_in(t.b());
select t.eq('but Raj''s', complete_recording_cleanup(:'job'), true);
-- Only deleting the account forgets the attempts.
select prepare_account_deletion();
select t.fails('still too many', $$select lookup_production_by_join_code('ABCDEF')$$, 'P0001', 'Too many join-code attempts%');
