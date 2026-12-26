-- U6: account deletion.
select t.sign_in(t.a());
select t.record(t.p1(), 1, 'ann1', '2026-12-01');
select t.record(t.p2(), 1, 'ann2', '2026-12-01');
select t.upload(t.object(t.p1(), 2, 'never-saved'));
insert into debug_reports(user_id, user_email, content) values (t.a(), 'ann@test', 'log');
select lookup_production_by_join_code('ABCDEF');
select create_production('33333333-3333-4333-8333-333333333333', 'Ann''s play', 'ANNANN');
select replace_script('33333333-3333-4333-8333-333333333333', t.lines('33333333-3333-4333-8333-333333333333', 2), '[]');
select create_cast_invitation(null, '33333333-3333-4333-8333-333333333333', 'X', 'Nobody yet', null, 'actor');
select t.sign_in(t.b());
select join_production('33333333-3333-4333-8333-333333333333', 'ANNANN', 'TWO', 'Raj');
select join_production('33333333-3333-4333-8333-333333333333', 'ANNANN', 'THREE', 'Raj');
select t.record('33333333-3333-4333-8333-333333333333', 1, 'raj-in-anns', '2026-12-01');
select t.record(t.p1(), 6, 'raj', '2026-12-01');
select t.admin();
-- A stray row that still names one of her files.
insert into recordings(production_id, line_id, user_id, audio_url, object_name)
  values (t.p1(), t.line(t.p1(), 4)::text, t.b(), 'u', t.object(t.p1(), 1, 'ann1'));
insert into cast_members_duplicate_archive select cm.*, cm.id, now() from cast_members cm where user_id = t.a();

select t.admin();
-- A stale queue row must not become a claim on a castmate's current take.
insert into recording_object_cleanup(production_id, requested_by, object_name) values (t.p1(), t.a(), t.object(t.p1(), 6, 'raj'));
select t.sign_in(t.a());
select delete_my_account() as answer \gset
select t.eq('deleted', :'answer'::json->>'deleted', 'true');
select t.eq('her files, and everybody''s in her production', (select array_agg(substring(name from '[^/]+$') order by name)
  from json_array_elements_text(:'answer'::json->'objects') name), array['ann1.m4a', 'never-saved.m4a', 'ann2.m4a', 'raj-in-anns.m4a']);
select t.eq('repeat after a lost reply', delete_my_account()::jsonb, :'answer'::jsonb);
select t.fails('no new uploads', $$select t.upload(t.object(t.p1(), 1, 'late'))$$, '42501');
select t.eq('a castmate''s take elsewhere is out of reach', t.storage_remove(t.object(t.p1(), 6, 'raj')), 0);
-- The app dies after the first file; everything can be repeated.
select t.eq('a castmate''s file in her production', t.storage_remove(t.object('33333333-3333-4333-8333-333333333333', 1, 'raj-in-anns')), 1);
select t.eq('the rest is still listed', json_array_length(complete_account_deletion()->'remaining'), 3);
select t.eq('own files', t.storage_remove(t.object(t.p1(), 1, 'ann1')) + t.storage_remove(t.object(t.p2(), 1, 'ann2'))
  + t.storage_remove(t.object(t.p1(), 2, 'never-saved')), 3);
-- Uploads that were committed in the instant the account went.
select t.admin();
insert into storage.objects(bucket_id, name, owner_id) values
  ('recordings', t.object(t.p1(), 5, 'straggler'), t.a()::text),
  ('recordings', t.object('33333333-3333-4333-8333-333333333333', 2, 'raj-straggler'), t.b()::text),
  ('recordings', t.object(t.p1(), 5, 'not-hers'), t.b()::text);
select t.sign_in(t.a());
select t.eq('stragglers are listed', json_array_length(complete_account_deletion()->'remaining'), 2);
select t.eq('stragglers go', t.storage_remove(t.object(t.p1(), 5, 'straggler'))
  + t.storage_remove(t.object('33333333-3333-4333-8333-333333333333', 2, 'raj-straggler')), 2);
select t.eq('not somebody else''s', t.storage_remove(t.object(t.p1(), 5, 'not-hers')), 0);
select t.eq('nothing left', complete_account_deletion()->>'remaining', '[]');
-- A deleted account's sign-in works until it expires. It gets one answer.
select t.fails('after deletion: ' || call, 'select ' || call, 'P0001', 'This account no longer exists') from unnest(array[
  $$create_production(null, 'x', 'ABCDEF')$$, $$create_production(null, 'x', 'NOBODY')$$, $$create_production(t.p1(), 'Hamlet', 'ABCDEF')$$,
  $$lookup_production_by_join_code('ABCDEF')$$, $$lookup_production_by_join_code('NOBODY')$$,
  $$fetch_cast_for_join(t.p1()::text, 'ABCDEF')$$, $$fetch_cast_for_join(t.p1()::text, 'NOBODY')$$,
  $$join_production(t.p1()::text, 'ABCDEF')$$, $$join_production(t.p1()::text, 'NOBODY')$$,
  $$claim_cast_invitation('cccccccc-0000-4000-8000-000000000003', 'ABCDEF')$$, $$claim_cast_invitation('cccccccc-0000-4000-8000-000000000003', 'NOBODY')$$]) call;
select t.fails('after deletion: organizer calls', $$select create_cast_invitation(null, t.p1(), 'X', '', null, 'actor')$$, 'P0001', 'Only the production organizer%');
select t.fails('after deletion: organizer calls', $$select replace_script(t.p1(), '[]', '[]')$$, 'P0001', 'Only the production organizer%');
select t.fails('after deletion: takes', $$select save_recording_metadata(t.p1(), t.line(t.p1(), 1)::text, t.a(), null, null, 'u', 'u', 1, now())$$, 'P0001', 'Users may save only%');
select t.fails('after deletion: uploads', $$select t.upload(t.object(t.p1(), 1, 'ghost'))$$, '42501');
select t.fails('after deletion: a production', $$insert into productions(title, organizer_id, status) values ('x', t.a(), 'draft')$$, '23503');
select t.fails('after deletion: a report', $$insert into debug_reports(user_id, content) values (t.a(), 'x')$$, '23503');
select t.eq('after deletion: nothing to read', (select count(*) from productions) + (select count(*) from script_lines)
  + (select count(*) from cast_members) + (select count(*) from recordings) + (select count(*) from storage.objects), 0::bigint);

select t.admin();
select t.eq('sign-in and profile gone', (select count(*) from auth.users u full join profiles p on p.id = u.id where coalesce(u.id, p.id) = t.a()), 0::bigint);
select t.eq('no trace', (select count(*) from cast_members where user_id = t.a()) + (select count(*) from recordings where user_id = t.a())
  + (select count(*) from debug_reports) + (select count(*) from join_code_attempts where user_id = t.a())
  + (select count(*) from cast_members_duplicate_archive) + (select count(*) from recording_object_cleanup)
  + (select count(*) from storage.objects where owner_id = t.a()::text), 0::bigint);
select t.eq('other people keep theirs', (select array_agg(title order by title) from productions), array['Hamlet', 'Macbeth']);
select t.eq('other takes stay', (select array_agg(substring(object_name from '[^/]+$') order by line_id desc) from recordings where user_id = t.b()),
  array['raj.m4a', 'ann1.m4a']);
select t.eq('other accounts stay', (select count(*) from auth.users), 3::bigint);

-- A file whose take was never saved, from someone who has left the cast.
select t.sign_in(t.x());
select join_production(t.p1()::text, 'ABCDEF', '', 'Sam');
select t.upload(t.object(t.p1(), 2, 'sam'));
delete from cast_members where user_id = t.x();
select t.eq('listed', json_array_length(delete_my_account()->'objects'), 1);
select t.eq('removed', t.storage_remove(t.object(t.p1(), 2, 'sam')), 1);
select t.eq('gone', complete_account_deletion()->>'remaining', '[]');
select t.admin();
select t.eq('no file is left on a list', (select count(*) from deleted_account_objects), 0::bigint);

-- A new table that points at auth.users without a cascade would make account
-- deletion fail. Handle it in delete_my_account, then list it here.
select t.eq('foreign keys to auth.users without a cascade',
  (select array_agg(conrelid::regclass::text || '.' || a.attname order by conrelid::regclass::text) from pg_constraint c
   join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
   where c.contype = 'f' and c.confrelid = 'auth.users'::regclass and c.confdeltype <> 'c'),
  array['cast_members.user_id', 'debug_reports.user_id', 'productions.organizer_id', 'recordings.user_id']);
