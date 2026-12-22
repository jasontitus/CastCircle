-- R8: one person, several parts. R23: invitation retries.
create function t.parts(who uuid, production uuid) returns text language sql security definer as $$
  select string_agg(coalesce(nullif(character_name, ''), '-') || '/' || role, ' ' order by character_name nulls first)
  from public.cast_members where user_id = who and production_id = production $$;

select t.sign_in(t.a());
select t.eq('second invitation', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF'), 'claimed');
select t.eq('both parts', t.parts(t.a(), t.p1()), 'GHOST/actor HAMLET/actor');
select t.eq('retry after a lost reply', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF'), 'claimed');
select t.eq('lower-case code', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'abcdef'), 'claimed');
select t.sign_in(t.b());
select t.eq('someone else', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF'), 'already_claimed');
select t.eq('wrong code', claim_cast_invitation('cccccccc-0000-4000-8000-000000000003', 'ZZZZZZ'), 'invalid_code');
select t.eq('unknown invitation', claim_cast_invitation('cccccccc-0000-4000-8000-0000000000ee', 'ABCDEF'), 'already_claimed');
select t.eq('refusals add nothing', t.parts(t.b(), t.p1()), 'HORATIO/actor');

-- The director can act, and stays the organizer.
select t.sign_in(t.d());
select t.eq('director claims a part', claim_cast_invitation('cccccccc-0000-4000-8000-000000000003', 'ABCDEF'), 'claimed');
select t.eq('organizer row stays', t.parts(t.d(), t.p1()), '-/organizer OSRIC/actor');
select create_production(p_id => t.p1(), p_title => 'Hamlet', p_join_code => 'ABCDEF');
select t.eq('retrying creation adds no row', t.parts(t.d(), t.p1()), '-/organizer OSRIC/actor');
select join_production(t.p1()::text, 'ABCDEF', 'YORICK', 'Dee');
select t.eq('director joins as well', t.parts(t.d(), t.p1()), '-/organizer OSRIC/actor YORICK/actor');

-- "I'm playing this" for an understudy part: invite, then claim the invitation.
select create_cast_invitation('cccccccc-0000-4000-8000-000000000013', t.p1(), 'YORICK', 'Dee', null, 'understudy');
select t.eq('director claims an understudy part', claim_cast_invitation('cccccccc-0000-4000-8000-000000000013', 'ABCDEF'), 'claimed');
select t.eq('with that role', (select role from cast_members where id = 'cccccccc-0000-4000-8000-000000000013'), 'understudy');
delete from cast_members where id = 'cccccccc-0000-4000-8000-000000000013';

-- Joining by code: a row per part, idempotent.
select t.sign_in(t.b());
select join_production(t.p1()::text, 'ABCDEF', 'CLAUDIUS', 'Raj')->>'id' as first \gset
select t.eq('same part, same row', join_production(t.p1()::text, 'ABCDEF', 'CLAUDIUS', 'Raj')->>'id', :'first');
select t.ok('no part, an existing row', join_production(t.p1()::text, 'ABCDEF', '', 'Raj')->>'id' is not null);
select t.eq('two parts', t.parts(t.b(), t.p1()), 'CLAUDIUS/actor HORATIO/actor');
select t.fails('join needs the code', $$select join_production(t.p1()::text, 'ZZZZZZ', 'X', 'Raj')$$, 'P0001', 'Invalid join code%');

-- Joining without a part, then choosing one, leaves one row.
select t.sign_in(t.x());
select join_production(t.p1()::text, 'ABCDEF', '', 'Sam')->>'id' as blank \gset
select t.eq('repeat', join_production(prod_id => t.p1()::text, code => 'ABCDEF')->>'id', :'blank');
select t.eq('part goes on the same row', join_production(t.p1()::text, 'ABCDEF', 'LAERTES', 'Sam')->>'id', :'blank');
select t.eq('one row', t.parts(t.x(), t.p1()), 'LAERTES/actor');
select t.sign_in(t.d());
select create_cast_invitation('cccccccc-0000-4000-8000-000000000011', t.p2(), 'MACDUFF', '', 's@test', 'understudy');
select t.sign_in(t.x());
select join_production(t.p2()::text, 'GHJKLM', '', 'Sam');
select t.eq('placeholder folds into the claim', claim_cast_invitation('cccccccc-0000-4000-8000-000000000011', 'GHJKLM'), 'claimed');
select t.eq('one row again', t.parts(t.x(), t.p2()), 'MACDUFF/understudy');
select t.eq('keeps the name typed when joining', (select display_name from cast_members where user_id = t.x() and production_id = t.p2()), 'Sam');

-- An invitation for a part the caller already holds merges.
select t.sign_in(t.d());
select create_cast_invitation('cccccccc-0000-4000-8000-000000000012', t.p1(), 'LAERTES', 'Samuel', null, 'actor');
select t.sign_in(t.x());
select t.eq('merge', claim_cast_invitation('cccccccc-0000-4000-8000-000000000012', 'ABCDEF'), 'claimed');
select t.eq('still one row', t.parts(t.x(), t.p1()), 'LAERTES/actor');
select t.eq('under the claimed id', (select id from cast_members where user_id = t.x() and production_id = t.p1()), 'cccccccc-0000-4000-8000-000000000012'::uuid);

-- Renaming one character onto another (a merge in the character manager).
select t.sign_in(t.d());
update cast_members set character_name = 'HAMLET' where id = 'cccccccc-0000-4000-8000-000000000002';
select t.eq('actor rows fold', t.parts(t.a(), t.p1()), 'HAMLET/actor');
update cast_members set character_name = 'YORICK' where user_id = t.d() and role = 'organizer' and production_id = t.p1();
update cast_members set character_name = 'YORICK' where user_id = t.d() and character_name = 'OSRIC';
select t.eq('the organizer role survives folding', t.parts(t.d(), t.p1()), 'YORICK/organizer');
select create_cast_invitation('cccccccc-0000-4000-8000-000000000014', t.p1(), 'YORICK', '', null, 'actor');
select claim_cast_invitation('cccccccc-0000-4000-8000-000000000014', 'ABCDEF');
select t.eq('and claiming the same part', t.parts(t.d(), t.p1()), 'YORICK/organizer');

-- Members still cannot promote themselves or take over a row.
select t.sign_in(t.a());
select t.fails('self promotion', $$update cast_members set role = 'organizer' where user_id = t.a()$$, 'P0001', '%authorized RPC%');
update cast_members set display_name = 'hacked' where user_id = t.b();
select t.eq('others are read only', (select count(*) from cast_members where display_name = 'hacked'), 0::bigint);
select t.fails('no direct insert', $$insert into cast_members(production_id, user_id, role) values (t.p1(), t.a(), 'actor')$$, '42501');
-- Leaving removes every part, as installed builds do it.
delete from cast_members where production_id = t.p1() and user_id = t.a();
select t.admin();
select t.eq('left', t.parts(t.a(), t.p1()), null);
select t.eq('other production kept', t.parts(t.a(), t.p2()), 'BANQUO/actor');

-- ── R23 ──
select t.sign_in(t.d());
select t.eq('retry of an unclaimed invitation',
  create_cast_invitation('cccccccc-0000-4000-8000-000000000011', t.p2(), 'MACDUFF', '', 's@test', 'understudy')->>'user_id', t.x()::text);
select create_cast_invitation('cccccccc-0000-4000-8000-000000000021', t.p2(), 'DUNCAN', 'Raj', null, 'actor');
select t.eq('same values', create_cast_invitation('cccccccc-0000-4000-8000-000000000021', t.p2(), 'DUNCAN', 'Raj', null, 'actor')->>'character_name', 'DUNCAN');
select t.fails('other values', $$select create_cast_invitation('cccccccc-0000-4000-8000-000000000021', t.p2(), 'LENNOX', 'Raj', null, 'actor')$$, 'P0001', '%different values%');
select t.sign_in(t.b());
select claim_cast_invitation('cccccccc-0000-4000-8000-000000000021', 'GHJKLM');
update cast_members set display_name = 'Rajesh' where id = 'cccccccc-0000-4000-8000-000000000021';
select t.sign_in(t.d());
select t.eq('retry after the claim', create_cast_invitation('cccccccc-0000-4000-8000-000000000021', t.p2(), 'DUNCAN', 'Raj', null, 'actor')->>'user_id', t.b()::text);
select t.fails('id from another production', $$select create_cast_invitation('cccccccc-0000-4000-8000-000000000021', t.p1(), 'DUNCAN', 'Raj', null, 'actor')$$, 'P0001', '%different values%');
