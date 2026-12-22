-- Run against a throwaway Postgres 16 with stub auth/storage schemas and every
-- file in supabase/migrations applied in order. Everything rolls back.
\set ON_ERROR_STOP off
\pset format unaligned
\pset tuples_only on
begin;
insert into auth.users(id,email) values
 ('00000000-0000-4000-8000-00000000000a','director@t'),('00000000-0000-4000-8000-00000000000b','actor@t');
create function pg_temp.as_user(u text) returns void language plpgsql as $$ begin
 perform set_config('request.jwt.sub',u,true); perform set_config('role','authenticated',true); end $$;
grant execute on function pg_temp.as_user(text) to public;
\set DIR '\'00000000-0000-4000-8000-00000000000a\''
\set ACT '\'00000000-0000-4000-8000-00000000000b\''
\set P '\'11111111-1111-4111-8111-111111111111\''
select pg_temp.as_user(:DIR);
select 'create', create_production(:P,'Hamlet','ABCDEF')->>'id';
select 'push script', replace_script(:P,
 '[{"id":"aaaaaaaa-0000-4000-8000-000000000001","production_id":"11111111-1111-4111-8111-111111111111","order_index":0,"line_number":1,"character":"HAMLET","line_text":"one"},
   {"id":"aaaaaaaa-0000-4000-8000-000000000002","production_id":"11111111-1111-4111-8111-111111111111","order_index":1,"line_number":2,"character":"HAMLET","line_text":"two"}]','[]') ->> 'line_count';
select 'invite Hamlet', create_cast_invitation('cccccccc-0000-4000-8000-000000000001',:P,'HAMLET','Ann',null,'actor')->>'id';
select 'invite Ghost',  create_cast_invitation('cccccccc-0000-4000-8000-000000000002',:P,'GHOST','Ann',null,'actor')->>'id';
select 'invite director as Osric', create_cast_invitation('cccccccc-0000-4000-8000-000000000003',:P,'OSRIC','Dir',null,'actor')->>'id';

\echo '== R: one person, two parts'
savepoint s; select 'director claims OSRIC', claim_cast_invitation('cccccccc-0000-4000-8000-000000000003','ABCDEF'); rollback to s;
select pg_temp.as_user(:ACT);
select 'actor claims HAMLET', claim_cast_invitation('cccccccc-0000-4000-8000-000000000001','ABCDEF');
savepoint s; select 'actor claims GHOST', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002','ABCDEF'); rollback to s;
select 'actor self-joins as GHOST -> returned id', join_production(:P::text,'ABCDEF','GHOST','Ann')->>'id';
select 'rows for actor', character_name from cast_members where user_id=:ACT;

\echo '== R: organizer retry of an invitation that was already claimed'
select pg_temp.as_user(:DIR);
savepoint s; select create_cast_invitation('cccccccc-0000-4000-8000-000000000001',:P,'HAMLET','Ann',null,'actor'); rollback to s;

\echo '== R: older take overwrites newer take'
reset role;
insert into storage.objects(bucket_id,name,owner_id) values
 ('recordings','11111111-1111-4111-8111-111111111111/HAMLET/l/new.m4a',:ACT),
 ('recordings','11111111-1111-4111-8111-111111111111/HAMLET/l/old.m4a',:ACT);
select pg_temp.as_user(:ACT);
select save_recording_metadata(:P,'aaaaaaaa-0000-4000-8000-000000000001',:ACT,null,null,'u/new','11111111-1111-4111-8111-111111111111/HAMLET/l/new.m4a',1,'2026-12-02');
select save_recording_metadata(:P,'aaaaaaaa-0000-4000-8000-000000000001',:ACT,null,null,'u/old','11111111-1111-4111-8111-111111111111/HAMLET/l/old.m4a',1,'2026-12-01');
select 'cloud now serves', audio_url, recorded_at::date from recordings;

\echo '== R: deleting a recorded line blocks the whole push'
select pg_temp.as_user(:DIR);
savepoint s; select replace_script(:P,'[{"id":"aaaaaaaa-0000-4000-8000-000000000002","production_id":"11111111-1111-4111-8111-111111111111","order_index":0,"line_number":2,"character":"HAMLET","line_text":"two EDITED"}]','[]'); rollback to s;

\echo '== R: stale device silently overwrites newer script'
select 'device A', replace_script(:P,'[{"id":"aaaaaaaa-0000-4000-8000-000000000001","production_id":"11111111-1111-4111-8111-111111111111","order_index":0,"line_number":1,"line_text":"A fixed typo"},{"id":"aaaaaaaa-0000-4000-8000-000000000002","production_id":"11111111-1111-4111-8111-111111111111","order_index":1,"line_number":2,"line_text":"two"}]','[]')->>'line_count';
select 'device B (stale)', replace_script(:P,'[{"id":"aaaaaaaa-0000-4000-8000-000000000001","production_id":"11111111-1111-4111-8111-111111111111","order_index":0,"line_number":1,"line_text":"one"},{"id":"aaaaaaaa-0000-4000-8000-000000000002","production_id":"11111111-1111-4111-8111-111111111111","order_index":1,"line_number":2,"line_text":"two, B edit"}]','[]')->>'line_count';
select 'result', line_text from script_lines order by order_index;

\echo '== R: web editor saveToCloud()'
with d as (delete from script_lines where production_id=:P returning 1) select 'rows deleted by web editor', count(*) from d;
savepoint s; insert into script_lines(id,production_id,order_index,line_text) values ('aaaaaaaa-0000-4000-8000-000000000009',:P,9,'x'); rollback to s;
\echo '== R: web editor createProduction()'
insert into productions(title,organizer_id,status) values('Web play',:DIR,'draft');
savepoint s; insert into cast_members(production_id,user_id,role) select id,:DIR,'organizer' from productions where title='Web play'; rollback to s;
select 'memberships app restore would find for Web play', count(*) from cast_members c join productions p on p.id=c.production_id where p.title='Web play';
\echo '== R: web editor join + invite'
savepoint s; select claim_cast_invitation(member_id => 'cccccccc-0000-4000-8000-000000000002'); rollback to s;
savepoint s; select join_production(prod_id => '11111111-1111-4111-8111-111111111111', char_name=>'', display_name=>'x', member_role=>'actor'); rollback to s;
savepoint s; insert into cast_members(production_id,character_name,role) values(:P,'YORICK','actor'); rollback to s;
rollback;
