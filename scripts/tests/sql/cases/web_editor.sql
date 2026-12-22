-- R7: the calls web-editor/index.html makes, by argument name as PostgREST
-- sends them, so a migration cannot break the web editor unnoticed.
select t.sign_in(t.d());
select t.eq('create', create_production(p_id => 'dddddddd-0000-4000-8000-000000000001', p_title => 'Web play', p_join_code => 'WEBWEB')->>'title', 'Web play');
select t.eq('visible to the app''s restore', (select count(*) from cast_members where user_id = t.d()
  and production_id = 'dddddddd-0000-4000-8000-000000000001'), 1::bigint);
select t.eq('save', replace_script(p_production_id => t.p1(), p_lines => t.lines(t.p1(), 6), p_scenes => t.scenes(t.p1(), 6))->>'scene_count', '2');
select t.eq('save with a base', replace_script(p_production_id => t.p1(), p_lines => t.lines(t.p1(), 6), p_scenes => t.scenes(t.p1(), 6),
  p_base_revision => t.revision(t.p1()))->>'line_count', '6');
select t.eq('invite', create_cast_invitation(p_id => null, p_production_id => t.p1(), p_character_name => 'YORICK',
  p_display_name => '', p_contact_info => null, p_role => 'actor')->>'character_name', 'YORICK');
select t.sign_in(t.x());
select t.eq('look up', lookup_production_by_join_code(lookup_code => 'abcdef')->>'title', 'Hamlet');
select t.ok('roster before joining', json_array_length(fetch_cast_for_join(prod_id => t.p1()::text, code => 'ABCDEF')) > 1);
select t.ok('join', join_production(prod_id => t.p1()::text, code => 'ABCDEF', char_name => '', display_name => 'Sam')->>'id' is not null);
select t.eq('claim', claim_cast_invitation(member_id => (select id::text from cast_members where character_name = 'YORICK'), code => 'ABCDEF'), 'claimed');
select t.eq('reads the whole script', (select count(*) from script_lines where production_id = t.p1()), 6::bigint);

-- The page as it was up to build 168. It adds the production itself and does
-- not notice that its own cast row is refused.
select t.sign_in(t.d());
insert into productions(title, organizer_id, status) values ('Old page', t.d(), 'draft')
  returning id as old_id, join_code as old_code \gset
select t.ok('gets a code', length(:'old_code') = 6);
select t.fails('its cast row', format($$insert into cast_members(production_id, user_id, role) values (%L, t.d(), 'organizer')$$, :'old_id'), '42501');
select t.eq('has its organizer anyway', (select array_agg(role) from cast_members where production_id = :'old_id'), array['organizer']);
select replace_script(:'old_id', t.lines(:'old_id', 6), t.scenes(:'old_id', 6));
select t.ok('can record', t.record(:'old_id', 1, 'dee', now()) is not null);
delete from cast_members where production_id = :'old_id';
select t.eq('a director reads the script without a cast row', (select count(*) from script_lines where production_id = :'old_id')
  + (select count(*) from script_scenes where production_id = :'old_id'), 8::bigint);
