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
insert into cast_members_duplicate_archive select cm.*, cm.id, now() from cast_members cm where user_id = t.a();

select t.sign_in(t.d());
select t.eq('impact counts people, not parts or yourself', (select jsonb_agg(p - 'production_id') from jsonb_array_elements(account_deletion_impact()) p),
  '[{"title":"Hamlet","cast_count":2},{"title":"Macbeth","cast_count":1}]'::jsonb);
select t.sign_in(t.b());
select t.eq('nothing organized', account_deletion_impact(), '[]'::jsonb);
select t.sign_in(t.a());
select t.eq('own production only', account_deletion_impact(),
  '[{"production_id":"33333333-3333-4333-8333-333333333333","title":"Ann''s play","cast_count":1}]'::jsonb);

select t.eq('refuses before preparation', delete_account(), false);
select prepare_account_deletion() as files \gset
select t.eq('her files and those in her production', jsonb_array_length(:'files'::jsonb), 4);
select t.eq('refuses while files remain', delete_account(), false);
-- The app dies after the first file; everything can be repeated.
select t.eq('first file', t.clean(json_build_array(:'files'::json->0)), 1);
select t.fails('no new uploads', $$select t.upload(t.object(t.p1(), 1, 'late'))$$, '42501');
select t.eq('the rest is handed out again', jsonb_array_length(prepare_account_deletion()), 3);
select t.eq('refuses again', delete_account(), false);
select t.eq('all files removed', t.clean(prepare_account_deletion()::json), 3);
select t.eq('nothing left to do', prepare_account_deletion(), '[]'::jsonb);
select t.eq('deleted', delete_account(), true);
select t.eq('repeat after a lost reply', delete_account(), true);
select t.eq('prepare after deletion', prepare_account_deletion(), '[]'::jsonb);

select t.admin();
select t.eq('sign-in and profile gone', (select count(*) from auth.users u full join profiles p on p.id = u.id where coalesce(u.id, p.id) = t.a()), 0::bigint);
select t.eq('no trace', (select count(*) from cast_members where user_id = t.a()) + (select count(*) from recordings where user_id = t.a())
  + (select count(*) from debug_reports) + (select count(*) from join_code_attempts where user_id = t.a())
  + (select count(*) from cast_members_duplicate_archive) + (select count(*) from recording_object_cleanup)
  + (select count(*) from storage.objects where owner_id = t.a()::text), 0::bigint);
select t.eq('other people keep theirs', (select array_agg(title order by title) from productions), array['Hamlet', 'Macbeth']);
select t.eq('other takes stay', (select array_agg(substring(object_name from '[^/]+$')) from recordings), array['raj.m4a']);
select t.eq('other accounts stay', (select count(*) from auth.users), 3::bigint);

-- A new table that points at auth.users without a cascade would make account
-- deletion fail. Handle it in prepare_account_deletion, then list it here.
select t.eq('foreign keys to auth.users without a cascade',
  (select array_agg(conrelid::regclass::text || '.' || a.attname order by conrelid::regclass::text) from pg_constraint c
   join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
   where c.contype = 'f' and c.confrelid = 'auth.users'::regclass and c.confdeltype <> 'c'),
  array['cast_members.user_id', 'debug_reports.user_id', 'productions.organizer_id', 'recordings.user_id']);
