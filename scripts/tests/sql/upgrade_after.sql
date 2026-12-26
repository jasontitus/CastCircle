select t.eq('no row lost', (select array[(select count(*) from cast_members), (select count(*) from recordings), (select count(*) from script_lines)]),
  (select array[members + 1, takes, lines] from t.counts));
select t.eq('every production has its organizer in the cast', (select array_agg(p.title || ' ' || cm.role || ' ' || cm.display_name order by p.title)
  from productions p join cast_members cm on cm.production_id = p.id and cm.user_id = p.organizer_id),
  array['Hamlet organizer ', 'Joined organizer Dee', 'Macbeth organizer ', 'No cast row organizer ']);
select t.eq('productions unchanged', (select jsonb_agg(p order by id) from productions p), (select productions from t.counts));
select t.ok('impossible time corrected', (select max(recorded_at) <= now() from recordings));
select t.sign_in(t.a());
select t.eq('the line it blocked accepts takes again', t.record(t.p1(), 3, 'a3-next', now())->>'saved', 'true');
select t.eq('an existing member claims a second part', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF'), 'claimed');
select t.sign_in(t.b());
select t.eq('files queued before the upgrade are removed', t.clean(claim_recording_cleanup(t.p1(), t.b())), 1);
select t.sign_in(t.d());
select t.fails('recorded lines stay protected', $$select replace_script(t.p1(), '[]', '[]')$$, 'CC002');
select t.eq('its script can be read again', (select count(*) from script_lines where production_id = '55555555-5555-4555-8555-555555555551'), 6::bigint);
select t.eq('build 168 save', replace_script(p_production_id => t.p1(), p_lines => t.lines(t.p1(), 6), p_scenes => t.scenes(t.p1(), 6))->>'line_count', '6');
