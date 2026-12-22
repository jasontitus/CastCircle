-- A project in use before this migration: several members, takes, queued files.
\ir fixture.sql
select t.sign_in(t.a());
select t.record(t.p1(), 1, 'a1', '2026-12-01');
select t.record(t.p1(), 3, 'a3', now() + interval '2 years');
select t.sign_in(t.b());
select t.record(t.p1(), 1, 'b1', '2026-12-01');
select t.record(t.p1(), 1, 'b1-newer', '2026-12-02');
select t.sign_in(t.x());
select join_production(t.p1()::text, 'ABCDEF', '', 'Sam');
select t.admin();
-- Productions made directly by the old web page: one without a cast row for its
-- organizer, one whose organizer then joined with the code.
select t.sign_in(t.d());
insert into productions(id, title, organizer_id, status) values
  ('55555555-5555-4555-8555-555555555551', 'No cast row', t.d(), 'draft'),
  ('55555555-5555-4555-8555-555555555552', 'Joined', t.d(), 'draft');
select replace_script('55555555-5555-4555-8555-555555555551', t.lines('55555555-5555-4555-8555-555555555551', 6), '[]');
select t.eq('the script cannot be read', (select count(*) from script_lines where production_id = '55555555-5555-4555-8555-555555555551'), 0::bigint);
select join_production('55555555-5555-4555-8555-555555555552', (select join_code from productions where title = 'Joined'), '', 'Dee');
select t.admin();
create table t.counts as select
  (select count(*) from cast_members) as members, (select count(*) from recordings) as takes,
  (select count(*) from script_lines) as lines, (select jsonb_agg(p order by id) from productions p) as productions;
