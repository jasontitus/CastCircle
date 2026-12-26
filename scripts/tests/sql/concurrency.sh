# Two sessions at once. Sourced by run.sh.
sql -d postgres -c 'create database race template cc'

# Start a transaction, run $2 as user $1, and hold it open for $3 seconds.
hold() {
  sql -d race >"$dir/hold.out" 2>&1 <<SQL &
set application_name = 'holder';
select t.sign_in($1);
begin;
$2;
select pg_sleep($3);
commit;
SQL
  holder=$!
  for _ in $(seq 100); do
    [[ $(sql -d race -At -c "select count(*) from pg_stat_activity where application_name = 'holder' and wait_event = 'PgSleep'") == 1 ]] && return
    sleep 0.05
  done
  echo "✗ the first session did not start:" >&2; cat "$dir/hold.out" >&2; return 1
}
finish() { wait "$holder" || { echo "✗ first session failed: $1" >&2; cat "$dir/hold.out" >&2; return 1; }; }
holding() { [[ $(sql -d race -At -c "select count(*) from pg_stat_activity where application_name = 'holder' and wait_event = 'PgSleep'") == 1 ]]; }
as() { sql -d race -c "select t.sign_in($1)" -c "$2" >/dev/null; }

cut_line_2="select replace_script(t.p1(), (select jsonb_agg(l || jsonb_build_object('order_index', n - 1) order by n)
  from jsonb_array_elements(t.lines(t.p1(), 6) - 1) with ordinality as x(l, n)), '[]', null"

# A save in one production does not hold up another one.
hold 't.d()' "$cut_line_2)" 3
as 't.d()' "set statement_timeout = '1s'; select replace_script(t.p2(), t.lines(t.p2(), 6), '[]')"
as 't.a()' "set statement_timeout = '1s'; select t.record(t.p2(), 1, 'free', now())"
holding || { echo "✗ the other production waited for the first save" >&2; exit 1; }
# A take for the line being cut waits, then is refused.
as 't.a()' "select t.fails('late take', \$\$select t.record(t.p1(), 2, 'late', now())\$\$, 'P0001', '%must reference a script line%')"
if holding; then echo "✗ the take did not wait for the script save" >&2; exit 1; fi
finish 'script save'
sql -d race -c "select t.eq('no take without a line', (select count(*) from recordings where line_id = t.line(t.p1(), 2)::text), 0::bigint)" >/dev/null

# The other way round: a take being saved is seen by the script save.
as 't.d()' "select replace_script(t.p1(), t.lines(t.p1(), 6), '[]')"
hold 't.a()' "select t.record(t.p1(), 2, 'first', now())" 2
as 't.b()' "set statement_timeout = '1s'; select t.record(t.p1(), 3, 'other', now())"
holding || { echo "✗ two actors waited for each other" >&2; exit 1; }
as 't.d()' "select t.fails('cut while recording', \$\$$cut_line_2)\$\$, 'CC002')"
finish 'recording save'

# Removing a recorded line while its actor saves a newer take: no deadlock,
# and no file is forgotten.
hold 't.a()' "select t.record(t.p1(), 2, 'second', now())" 1
as 't.d()' "$cut_line_2, array[t.line(t.p1(), 2)])"
finish 'recording save'
sql -d race -c "select t.eq('no take left', (select count(*) from recordings where line_id = t.line(t.p1(), 2)::text), 0::bigint)" \
  -c "select t.eq('both files queued', (select count(*) from recording_object_cleanup where object_name like t.object(t.p1(), 2, '%')), 2::bigint)" >/dev/null

# Two takes of one line at once: the newer one stays, whichever ends last.
hold 't.b()' "select t.record(t.p1(), 5, 'newer', '2026-12-02')" 1
as 't.b()' "select t.eq('older', t.record(t.p1(), 5, 'older', '2026-12-01')->>'superseded', 'true')"
finish 'newer take'
sql -d race -c "select t.eq('newer stays', (select count(*) from recordings where object_name = t.object(t.p1(), 5, 'newer')), 1::bigint)" >/dev/null

# Two devices save from the same revision: one wins, the other is told.
base=$(sql -d race -At -c 'select t.revision(t.p1())')
hold 't.d()' "select replace_script(t.p1(), jsonb_set(t.lines(t.p1(), 6), '{0,line_text}', '\"device A\"'), '[]', '$base')" 1
as 't.d()' "select t.fails('device B', \$\$select replace_script(t.p1(), t.lines(t.p1(), 6), '[]', '$base')\$\$, 'CC001')"
finish 'device A'

# Two productions save the same new line id at once: neither changes the other.
as 't.b()' "select create_production('44444444-4444-4444-8444-444444444444', 'Other', 'OTHERS')"
as 't.b()' "select replace_script('44444444-4444-4444-8444-444444444444', '[]', '[]')"
hold 't.d()' "select replace_script(t.p2(), t.lines(t.p2(), 6) || t.edit(t.p1(), 9, jsonb_build_object('production_id', t.p2(), 'order_index', 6)), t.scenes(t.p2(), 6))" 1
as 't.b()' "select t.fails('same id', \$\$select replace_script('44444444-4444-4444-8444-444444444444', jsonb_build_array(
  t.edit(t.p1(), 9, '{\"production_id\":\"44444444-4444-4444-8444-444444444444\",\"order_index\":6,\"line_text\":\"other\"}')), '[]')\$\$, 'CC004')"
finish 'first production'
sql -d race -c "select t.eq('line kept', (select line_text from script_lines where id = t.line(t.p1(), 9)), 'line 9')" >/dev/null
# The same for a scene, sent with a list of changes.
as 't.d()' "select replace_script(t.p2(), t.lines(t.p2(), 6), '[]')"
hold 't.d()' "select replace_script(t.p2(), t.lines(t.p2(), 6), t.scenes(t.p2(), 6))" 1
as 't.b()' "select t.fails('same scene id', \$\$select save_script_changes('44444444-4444-4444-8444-444444444444',
  t.revision('44444444-4444-4444-8444-444444444444'), '[]', '{}', jsonb_build_array((t.scenes(t.p2(), 6)->0)
    || '{\"production_id\":\"44444444-4444-4444-8444-444444444444\",\"scene_name\":\"other\"}'), 0)\$\$, 'CC004')"
finish 'first production, scenes'
sql -d race -c "select t.eq('scene kept', (select scene_name from script_scenes where id = t.scene(t.p2(), 1)), 'SCENE 1')" >/dev/null

# The same person claims and joins the same part from two devices.
hold 't.b()' "select join_production(t.p1()::text, 'ABCDEF', 'GHOST', 'Raj')" 1
as 't.b()' "select t.eq('claim', claim_cast_invitation('cccccccc-0000-4000-8000-000000000002', 'ABCDEF'), 'claimed')"
finish 'join'
sql -d race -c "select t.eq('one row', (select count(*) from cast_members where user_id = t.b() and character_name = 'GHOST'), 1::bigint)" >/dev/null

# Somebody asks for another part with the code they know, in the moment they are
# being removed: they stay out.
invited="'cccccccc-0000-4000-8000-000000000003'"
for request in "t.fails('join', \$\$select join_production(t.p1()::text, 'ABCDEF', 'LAERTES', 'Ann')\$\$, 'P0001', 'Invalid join code%')" \
               "t.eq('claim', claim_cast_invitation($invited, 'ABCDEF'), 'invalid_code')"; do
  hold 't.d()' "select remove_cast_member(t.p1(), 'cccccccc-0000-4000-8000-000000000001')" 1
  as 't.a()' "select $request"
  finish 'removal'
  sql -d race -c "select t.eq('out', (select count(*) from cast_members where production_id = t.p1() and user_id = t.a()), 0::bigint)" \
    -c "update productions set join_code = 'ABCDEF' where id = t.p1()" \
    -c "insert into cast_members (id, production_id, user_id, character_name) values ('cccccccc-0000-4000-8000-000000000001', t.p1(), t.a(), 'HAMLET')" >/dev/null
done

# Deleting a production while its script is being saved.
hold 't.d()' "select replace_script(t.p1(), t.lines(t.p1(), 6), '[]')" 1
as 't.d()' "select t.eq('delete', delete_production(t.p1())->>'deleted', 'true')"
finish 'script save before delete'

# Deleting an account while a script of its production is being saved: the save
# holds the lines and still has to write the production row.
hold 't.d()' "select t.admin(); select lock_production_script(t.p2(), true);
  update script_lines set line_text = 'saving' where production_id = t.p2();
  select pg_sleep(1); update productions set script_revision = gen_random_uuid() where id = t.p2()" 0
as 't.d()' "select t.eq('delete', delete_my_account()->>'deleted', 'true')"
finish 'script save before account deletion'
sql -d race -c "select t.eq('production gone', (select count(*) from productions where id = t.p2()), 0::bigint)" >/dev/null
echo "✓ concurrency"
