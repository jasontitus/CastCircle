-- 300 productions x 15 cast; P1 = 4,000 lines, P2..P62 = 1,200 lines each; recordings for every line of P1..P6
set session_replication_role = replica;
insert into auth.users(id,email) select ('00000000-0000-0000-0000-'||lpad(i::text,12,'0'))::uuid,'u'||i from generate_series(1,2000) i;
insert into public.productions(id,title,organizer_id,join_code) select ('10000000-0000-0000-0000-'||lpad(i::text,12,'0'))::uuid,'P'||i,('00000000-0000-0000-0000-'||lpad(((i%2000)+1)::text,12,'0'))::uuid,'C'||lpad(i::text,5,'0') from generate_series(1,300) i;
insert into public.cast_members(production_id,user_id,character_name,display_name,role)
 select ('10000000-0000-0000-0000-'||lpad(i::text,12,'0'))::uuid,('00000000-0000-0000-0000-'||lpad((((i*7+j)%2000)+1)::text,12,'0'))::uuid,'C'||j,'d', case when j=1 then 'organizer' else 'actor' end from generate_series(1,300) i, generate_series(1,15) j on conflict do nothing;
insert into public.script_lines(id,production_id,order_index,act,scene,line_number,character,line_text)
 select gen_random_uuid(),('10000000-0000-0000-0000-'||lpad(i::text,12,'0'))::uuid,j,'ACT I','SCENE '||(j/60),j,'CHAR'||(j%12),repeat('word of dialogue ',6)||j
 from generate_series(1,62) i, generate_series(0,3999) j where j < case when i=1 then 4000 else 1200 end;
insert into public.recordings(production_id,line_id,user_id,audio_url,duration_ms,object_name)
 select sl.production_id,sl.id::text,('00000000-0000-0000-0000-'||lpad((((2*7+2)%2000)+1)::text,12,'0'))::uuid,'https://x/storage/v1/object/public/recordings/'||sl.production_id||'/CHAR/'||sl.id||'/1.m4a',3000,'o'||sl.id
 from public.script_lines sl where sl.production_id in (select id from public.productions where title in ('P1','P2','P3','P4','P5','P6'));
set session_replication_role = origin;
vacuum analyze;
