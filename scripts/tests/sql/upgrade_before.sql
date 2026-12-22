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
create table t.counts as select
  (select count(*) from cast_members) as members, (select count(*) from recordings) as takes,
  (select count(*) from script_lines) as lines, (select jsonb_agg(p order by id) from productions p) as productions;
