begin; select set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-000000000010","role":"authenticated"}',true); set local role authenticated;
explain (analyze,buffers off) select * from script_lines where production_id='10000000-0000-0000-0000-000000000001' order by order_index;
explain (analyze,buffers off) select line_id,user_id,audio_url,duration_ms,recorded_at from recordings where production_id='10000000-0000-0000-0000-000000000001';
rollback;
