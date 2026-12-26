-- R5, R14, F4, F7: replace_script and save_script_changes.
select t.sign_in(t.a());
select t.eq('take saved', t.record(t.p1(), 1, 'a1', '2026-12-01')->>'saved', 'true');
select t.sign_in(t.b());
select t.record(t.p1(), 1, 'b1', '2026-12-01');
select t.record(t.p1(), 6, 'b6', '2026-12-01');
select t.sign_in(t.d());

-- ── R14: a stale device cannot overwrite newer edits ──
select t.revision(t.p1()) as base \gset
select replace_script(p_production_id => t.p1(),
  p_lines => jsonb_set(t.lines(t.p1(), 6), '{2,line_text}', '"typo fixed"'),
  p_scenes => t.scenes(t.p1(), 6), p_base_revision => :'base') ->> 'revision' as second \gset
select t.ok('a save returns the new revision', :'second' <> :'base' and t.revision(t.p1()) = :'second');
select t.eq('stale base: detail is the current revision',
  t.fails('stale base', format($$select replace_script(t.p1(), t.lines(t.p1(), 6), t.scenes(t.p1(), 6), %L)$$, :'base'),
    'CC001', 'The script changed on another device'), :'second');
select t.ok('the newer edit survives', t.script(t.p1()) like '%2:typo fixed%');
select t.fails('stale incremental base', format($$select save_script_changes(t.p1(), %L, '[]', '{}', t.scenes(t.p1(), 6), 6)$$, :'base'), 'CC001');
select t.fails('missing incremental base', $$select save_script_changes(t.p1(), null, '[]', '{}', t.scenes(t.p1(), 6), 6)$$, 'CC001');
select t.eq('build 168 sends no base and still saves',
  replace_script(p_production_id => t.p1(), p_lines => t.lines(t.p1(), 6), p_scenes => t.scenes(t.p1(), 6))->>'line_count', '6');
select t.eq('stored script', t.script(t.p1()), '0:line 1 1:line 2 2:line 3 3:line 4 4:line 5 5:line 6');

-- ── R5: recorded lines need to be named before they go ──
select t.fails('cutting recorded lines', $$select replace_script(t.p1(), t.lines(t.p1(), 6) - 0 - 4, '[]')$$,
  'CC002', 'Recorded script lines cannot be removed') as blocked \gset
select t.eq('blocked lines, in script order, with names', :'blocked'::jsonb, jsonb_build_array(
  jsonb_build_object('line_id', t.line(t.p1(), 1), 'character', 'HAMLET', 'line_text', 'line 1',
    'recorded_by', '["Ann","Raj"]'::jsonb),
  jsonb_build_object('line_id', t.line(t.p1(), 6), 'character', 'GHOST', 'line_text', 'line 6',
    'recorded_by', '["Raj"]'::jsonb)));
select t.fails('naming only one of two', $$select replace_script(t.p1(), t.lines(t.p1(), 6) - 0 - 4, '[]', null, array[t.line(t.p1(), 1)])$$, 'CC002');
select t.fails('a NULL does not name anything', $$select replace_script(t.p1(), t.lines(t.p1(), 6) - 0, '[]', null, array[null]::uuid[])$$, 'CC002');
select t.fails('incremental delete of a recorded line', format($$select save_script_changes(t.p1(), %L,
  '[]', array[t.line(t.p1(), 6)], t.scenes(t.p1(), 4), 5)$$, t.revision(t.p1())), 'CC002');
select t.eq('refused saves change nothing', t.script(t.p1()), '0:line 1 1:line 2 2:line 3 3:line 4 4:line 5 5:line 6');
-- An unrecorded line needs no permission.
select replace_script(t.p1(), jsonb_set(t.lines(t.p1(), 6) - 5, '{0,line_text}', '"line 1"') || t.edit(t.p1(), 6, '{"order_index":5}'), '[]');
-- Naming a line that stays in the script keeps its takes.
select replace_script(t.p1(), t.lines(t.p1(), 6), t.scenes(t.p1(), 6), null, array[t.line(t.p1(), 1), t.line(t.p2(), 1)]);
select t.admin();
select t.eq('takes of kept lines stay', (select count(*) from recordings), 3::bigint);
select t.sign_in(t.d());
select replace_script(t.p1(), (select jsonb_agg(jsonb_set(l, '{order_index}', to_jsonb(n - 1)) order by n)
  from jsonb_array_elements(t.lines(t.p1(), 6) - 0) with ordinality as x(l, n)), '[]', null, array[t.line(t.p1(), 1)]);
select t.eq('named line removed', t.script(t.p1()), '0:line 2 1:line 3 2:line 4 3:line 5 4:line 6');
select t.admin();
select t.eq('only its takes are gone', (select string_agg(line_id, ',') from recordings), t.line(t.p1(), 6)::text);
select t.eq('their audio is queued for the organizer',
  (select array_agg(object_name order by object_name) from recording_object_cleanup where requested_by = t.d()),
  array[t.object(t.p1(), 1, 'a1'), t.object(t.p1(), 1, 'b1')]);
select t.sign_in(t.d());
select t.eq('and can really be deleted', t.clean(claim_recording_cleanup(t.p1(), t.d())), 2);

-- ── F7: incremental saves ──
select replace_script(t.p2(), t.lines(t.p2(), 6), t.scenes(t.p2(), 6));
select t.admin();
update script_lines set updated_at = '2026-01-01' where production_id = t.p2();
select t.sign_in(t.d());
select save_script_changes(p_production_id => t.p2(), p_base_revision => t.revision(t.p2()),
  p_upserts => jsonb_build_array(t.edit(t.p2(), 3, '{"line_text":"edited"}')),
  p_deleted_ids => '{}', p_scenes => t.scenes(t.p2(), 6), p_line_count => 6) as saved \gset
select t.eq('reply has the counts', (:'saved'::jsonb - 'revision'), '{"line_count":6,"scene_count":2}'::jsonb);
select t.eq('reply has the revision', :'saved'::jsonb->>'revision', t.revision(t.p2())::text);
select t.eq('one line edited', t.script(t.p2()), '0:line 1 1:line 2 2:edited 3:line 4 4:line 5 5:line 6');
select t.admin();
select t.eq('only that row was written', (select count(*) from script_lines where production_id = t.p2() and updated_at > '2026-01-02'), 1::bigint);
select t.eq('shared speakers survive', (select multi_characters from script_lines where id = t.line(t.p2(), 2)), '["GHOST","HORATIO"]'::jsonb);
select t.sign_in(t.d());
-- Insert one line at the top and delete the last: every other row shifts.
select save_script_changes(t.p2(), t.revision(t.p2()),
  (select jsonb_agg(t.edit(t.p2(), n, jsonb_build_object('order_index', n))) from generate_series(1, 5) n)
    || t.edit(t.p2(), 7, '{"order_index":0,"line_text":"new"}'),
  array[t.line(t.p2(), 6)], t.scenes(t.p2(), 6), 6);
select t.eq('insert, shift and delete', t.script(t.p2()), '0:new 1:line 1 2:line 2 3:line 3 4:line 4 5:line 5');
-- Swap two lines.
select save_script_changes(t.p2(), t.revision(t.p2()),
  jsonb_build_array(t.edit(t.p2(), 1, '{"order_index":2}'), t.edit(t.p2(), 2, '{"order_index":1}')),
  '{}', t.scenes(t.p2(), 6), 6);
select t.eq('swap', t.script(t.p2()), '0:new 1:line 2 2:line 1 3:line 3 4:line 4 5:line 5');
-- Change lists that do not add up save nothing.
select t.fails('wrong total', $$select save_script_changes(t.p2(), t.revision(t.p2()), '[]', '{}', t.scenes(t.p2(), 6), 7)$$, 'CC003');
select t.fails('missing total', $$select save_script_changes(t.p2(), t.revision(t.p2()), '[]', '{}', t.scenes(t.p2(), 6), null)$$, 'CC003');
select t.fails('gap', $$select save_script_changes(t.p2(), t.revision(t.p2()), '[]', array[t.line(t.p2(), 3)], t.scenes(t.p2(), 6), 5)$$, 'CC003');
select t.fails('two lines in one place', $$select save_script_changes(t.p2(), t.revision(t.p2()),
  jsonb_build_array(t.edit(t.p2(), 1, '{"order_index":4}')), '{}', t.scenes(t.p2(), 6), 6)$$, 'CC003');
select t.fails('changed and deleted', $$select save_script_changes(t.p2(), t.revision(t.p2()),
  jsonb_build_array(t.edit(t.p2(), 1, '{}')), array[t.line(t.p2(), 1)], t.scenes(t.p2(), 6), 5)$$, 'CC003');
select t.eq('nothing changed', t.script(t.p2()), '0:new 1:line 2 2:line 1 3:line 3 4:line 4 5:line 5');
-- Recorded line, named.
select t.sign_in(t.a());
select t.record(t.p2(), 5, 'a5', '2026-12-01');
select t.sign_in(t.d());
select save_script_changes(t.p2(), t.revision(t.p2()), '[]', array[t.line(t.p2(), 5)], t.scenes(t.p2(), 4), 5, array[t.line(t.p2(), 5)]);
select t.eq('recorded line removed incrementally', t.script(t.p2()), '0:new 1:line 2 2:line 1 3:line 3 4:line 4');
select t.eq('its audio is cleaned', t.clean(claim_recording_cleanup(t.p2(), t.d())), 1);
-- Empty script and scene reorder.
select t.eq('empty script', replace_script(t.p2(), '[]', '[]')->>'line_count', '0');
select t.eq('first lines incrementally', save_script_changes(t.p2(), t.revision(t.p2()), t.lines(t.p2(), 6), '{}', t.scenes(t.p2(), 6), 6)->>'line_count', '6');
select replace_script(t.p2(), t.lines(t.p2(), 6), jsonb_build_array(
  (t.scenes(t.p2(), 6)->0) || '{"sort_order":1}', (t.scenes(t.p2(), 6)->1) || '{"sort_order":0}'));
select t.admin();
select t.eq('scenes reordered', (select array_agg(scene_name order by sort_order) from script_scenes where production_id = t.p2()), array['SCENE 2','SCENE 1']);
select t.eq('production counts', (select array[script_line_count, script_scene_count] from productions where id = t.p2()), array[6, 2]);

-- ── Payload checks ──
select t.sign_in(t.d());
select t.fails('lines of another production by id', $$select replace_script(t.p2(),
  jsonb_build_array(t.edit(t.p1(), 2, jsonb_build_object('production_id', t.p2(), 'order_index', 0))), '[]')$$,
  'CC004', '%owned by another production%') as taken \gset
select t.eq('names the ids', :'taken'::jsonb, jsonb_build_array(t.line(t.p1(), 2)));
select t.fails('the same through changes', $$select save_script_changes(t.p2(), t.revision(t.p2()),
  jsonb_build_array(t.edit(t.p1(), 2, jsonb_build_object('production_id', t.p2(), 'order_index', 6))), '{}', t.scenes(t.p2(), 6), 7)$$,
  'CC004', '%owned by another production%');
select t.fails('duplicate order', $$select replace_script(t.p2(), t.lines(t.p2(), 2) || t.edit(t.p2(), 3, '{"order_index":0}'), '[]')$$, 'P0001', '%duplicate%');
select t.fails('null lines', $$select replace_script(t.p2(), null, '[]')$$, 'P0001', '%arrays%');
select t.fails('null scenes', $$select save_script_changes(t.p2(), t.revision(t.p2()), '[]', '{}', null, 6)$$, 'P0001', '%arrays%');
-- Deleting ids of another production does nothing to it.
select t.script(t.p1()) as other \gset
select save_script_changes(t.p2(), t.revision(t.p2()), '[]', array[t.line(t.p1(), 2)], t.scenes(t.p2(), 6), 6);
select t.eq('other production untouched', t.script(t.p1()), :'other');

-- ── A cut line stays the production's own, so it can always be put back ──
select create_production('66666666-6666-4666-8666-666666666666', 'Third', 'THIRDS');
select replace_script(t.p2(), t.lines(t.p2(), 6), t.scenes(t.p2(), 6));
select save_script_changes(t.p2(), t.revision(t.p2()), '[]', array[t.line(t.p2(), 6)], t.scenes(t.p2(), 6) - 1, 5);
select replace_script(t.p2(), t.lines(t.p2(), 3), t.scenes(t.p2(), 6) - 1);
select t.admin();
create function t.elsewhere(lines jsonb, scenes jsonb) returns text language sql as $$
  select format('select replace_script(%L, %L, %L)', p, (select coalesce(jsonb_agg(l || jsonb_build_object('production_id', p, 'order_index', n)), '[]') from jsonb_array_elements(lines) with ordinality x(l, n)),
    (select coalesce(jsonb_agg(l || jsonb_build_object('production_id', p)), '[]') from jsonb_array_elements(scenes) l))
  from (values ('66666666-6666-4666-8666-666666666666'::uuid)) v(p) $$;
select t.sign_in(t.d());
select t.eq('cut lines, named', t.fails('cut lines', t.elsewhere(t.lines(t.p2(), 6), '[]'), 'CC004')::jsonb,
  (select jsonb_agg(t.line(t.p2(), n) order by n) from generate_series(1, 6) n));
select t.fails('only the cut ones', t.elsewhere(jsonb_build_array(t.edit(t.p2(), n, '{}')), '[]'), 'CC004') from generate_series(4, 6) n;
select t.fails('a cut scene', t.elsewhere('[]', t.scenes(t.p2(), 6) - 0), 'CC004');
select t.eq('back in one save', replace_script(t.p2(), t.lines(t.p2(), 5), t.scenes(t.p2(), 6))->>'line_count', '5');
select t.eq('and in a list of changes', save_script_changes(t.p2(), t.revision(t.p2()), jsonb_build_array(t.edit(t.p2(), 6, '{}')), '{}', t.scenes(t.p2(), 6), 6)->>'line_count', '6');
select t.eq('cut and back again', replace_script(t.p2(), t.lines(t.p2(), 5), '[]')->>'line_count', '5');
select t.eq('twice', replace_script(t.p2(), t.lines(t.p2(), 6), t.scenes(t.p2(), 6))->>'line_count', '6');
-- Lines and scenes are told apart: an id of one kind says nothing about the other.
do $$ begin
  execute t.elsewhere(jsonb_build_array(t.edit(t.p2(), 1, jsonb_build_object('id', t.scene(t.p2(), 1)))), '[]');
  execute t.elsewhere('[]', '[]');
end $$;
select t.eq('its scene still saves', replace_script(t.p2(), t.lines(t.p2(), 6), t.scenes(t.p2(), 6))->>'scene_count', '2');
select t.fails('not readable', 'select * from removed_script_ids', '42501');
select delete_production('66666666-6666-4666-8666-666666666666');
select t.admin();
select t.eq('forgotten with the production', (select count(*) from removed_script_ids where production_id = '66666666-6666-4666-8666-666666666666'), 0::bigint);

-- F18
select t.admin();
select t.eq('realtime carries recordings only',
  (select array_agg(tablename::text) from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public'), array['recordings']);

-- ── F4: a long, fully recorded script saves quickly ──
-- The old plan compared every take with every line (about 5 s for this size).
set session_replication_role = replica;
insert into script_lines(id, production_id, order_index, line_number, character, line_text)
  select t.line(t.p2(), n), t.p2(), n - 1, n, 'HAMLET', 'line ' || n from generate_series(7, 4000) n;
insert into recordings(production_id, line_id, user_id, audio_url)
  select t.p2(), t.line(t.p2(), n)::text, t.a(), 'u' from generate_series(1, 4000) n;
set session_replication_role = origin;
analyze;
select t.sign_in(t.d());
create temp table long_script as select t.lines(t.p2(), 4000) as lines;
set statement_timeout = '3s';
select replace_script(t.p2(), lines, t.scenes(t.p2(), 4000)) from long_script;
reset statement_timeout;
