-- Removing somebody who has joined changes the join code with it.
create function t.code(production uuid) returns text language sql security definer as
  $$ select join_code from public.productions where id = production $$;

-- Ann has a second part. Taking one away leaves her in the cast, so the code
-- stays.
select t.sign_in(t.a());
select claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF');
select t.sign_in(t.d());
select t.eq('one of two parts',
  remove_cast_member(t.p1(), 'cccccccc-0000-4000-8000-000000000001')::jsonb,
  '{"removed": true, "join_code": "ABCDEF"}'::jsonb);
select t.sign_in(t.a());
select t.eq('still in the cast', (select count(*) from script_lines where production_id = t.p1()), 6::bigint);

-- Her last part: she is out, and nothing she knows lets her back in.
select t.sign_in(t.d());
select remove_cast_member(t.p1(), 'cccccccc-0000-4000-8000-000000000002')->>'join_code' as new_code \gset
select t.eq('the new code is stored', t.code(t.p1()), :'new_code');
select t.ok('and is another one', :'new_code' <> 'ABCDEF' and :'new_code' ~ '^[A-HJ-NP-Z2-9]{6}$');
select t.sign_in(t.a());
select t.fails('joining', $$select join_production(t.p1()::text, 'ABCDEF', '', 'Ann')$$, 'P0001', 'Invalid join code%');
select t.eq('claiming an open part', claim_cast_invitation('cccccccc-0000-4000-8000-000000000003', 'ABCDEF'), 'invalid_code');
select t.fails('the cast list', $$select fetch_cast_for_join(t.p1()::text, 'ABCDEF')$$, 'P0001', 'Invalid join code%');
select t.ok('the lookup', lookup_production_by_join_code('ABCDEF') is null);
select t.eq('the script', (select count(*) from script_lines where production_id = t.p1()), 0::bigint);
select t.eq('the production with its new code', (select count(*) from productions where id = t.p1()), 0::bigint);

-- Everybody else stays, and new people join with the new code.
select t.sign_in(t.b());
select t.eq('the others stay', (select count(*) from script_lines where production_id = t.p1()), 6::bigint);
select t.sign_in(t.x());
select t.ok('new people', join_production(t.p1()::text, :'new_code', 'LAERTES', 'Sam')->>'id' is not null);

-- A repeated call after a lost reply changes nothing more.
select t.sign_in(t.d());
select t.eq('repeated',
  remove_cast_member(t.p1(), 'cccccccc-0000-4000-8000-000000000002')::jsonb,
  jsonb_build_object('removed', false, 'join_code', :'new_code'));
-- The organizer's own rows and other productions are out of its reach.
select t.eq('not the organizer', remove_cast_member(t.p1(),
  (select id from cast_members where production_id = t.p1() and user_id = t.d() limit 1))->>'removed', 'false');
select t.eq('not from another production', remove_cast_member(t.p2(),
  (select id from cast_members where production_id = t.p1() and user_id = t.b() limit 1))->>'removed', 'false');

-- Changing the code on its own.
select change_join_code(t.p1()) as third_code \gset
select t.ok('changed', :'third_code' <> :'new_code' and t.code(t.p1()) = :'third_code');
select t.eq('the other production keeps its code', t.code(t.p2()), 'GHJKLM');

-- Only the organizer may do either.
select t.sign_in(t.b());
select t.fails('an actor changes the code', $$select change_join_code(t.p1())$$, 'P0001', 'Only the production organizer%');
select t.fails('an actor removes somebody', $$select remove_cast_member(t.p1(), 'cccccccc-0000-4000-8000-000000000003')$$, 'P0001', 'Only the production organizer%');
select t.fails('the helper', $$select renew_join_code(t.p1())$$, '42501');
select t.sign_out();
select t.fails('signed out', $$select change_join_code(t.p1())$$, '42501');
select t.fails('signed out, removing', $$select remove_cast_member(t.p1(), 'cccccccc-0000-4000-8000-000000000003')$$, '42501');

-- Installed builds delete the row directly. That still works and leaves the
-- code alone, which they could not show.
select t.sign_in(t.d());
delete from cast_members where production_id = t.p1() and user_id = t.b();
select t.eq('build 168', t.code(t.p1()), :'third_code');
