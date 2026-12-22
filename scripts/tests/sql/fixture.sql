-- Two productions of six lines, made only through calls build 168 makes. Ann
-- and Raj have joined p1; Ann has joined p2.
select t.sign_in(t.d());
select create_production(p_id => t.p1(), p_title => 'Hamlet', p_join_code => 'ABCDEF');
select create_production(p_id => t.p2(), p_title => 'Macbeth', p_join_code => 'GHJKLM');
select replace_script(p_production_id => t.p1(), p_lines => t.lines(t.p1(), 6), p_scenes => t.scenes(t.p1(), 6));
select replace_script(p_production_id => t.p2(), p_lines => t.lines(t.p2(), 6), p_scenes => t.scenes(t.p2(), 6));
select create_cast_invitation('cccccccc-0000-4000-8000-000000000001', t.p1(), 'HAMLET', 'Ann', null, 'actor');
select create_cast_invitation('cccccccc-0000-4000-8000-000000000002', t.p1(), 'GHOST', 'Ann', null, 'actor');
select create_cast_invitation('cccccccc-0000-4000-8000-000000000003', t.p1(), 'OSRIC', 'Dee', null, 'actor');
select t.sign_in(t.a());
select t.eq('claim', claim_cast_invitation('cccccccc-0000-4000-8000-000000000001', 'ABCDEF'), 'claimed');
select join_production(prod_id => t.p2()::text, code => 'GHJKLM', char_name => 'BANQUO', display_name => 'Ann');
select t.sign_in(t.b());
select join_production(prod_id => t.p1()::text, code => 'ABCDEF', char_name => 'HORATIO', display_name => 'Raj');
select t.admin();
