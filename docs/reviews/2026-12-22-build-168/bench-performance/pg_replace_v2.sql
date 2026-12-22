-- one autosave: full payload, one word changed. :pid = production, organizer = productions.organizer_id
\timing off
select set_config('b.lines',(select jsonb_agg(jsonb_build_object('id',id,'production_id',production_id,'order_index',order_index,'act',act,'scene',scene,'line_number',line_number,'character',character,'line_text',line_text,'line_type',line_type,'stage_direction',stage_direction,'multi_characters',multi_characters))::text from script_lines where production_id=:'pid'),false) is not null;
select octet_length(current_setting('b.lines')) as payload_bytes;
select set_config('request.jwt.claims',json_build_object('sub',(select organizer_id from productions where id=:'pid'),'role','authenticated')::text,false) is not null;
\timing on
select (replace_script_v2(:'pid',current_setting('b.lines')::jsonb,'[]'::jsonb))->>'line_count';
select (replace_script_v2(:'pid',current_setting('b.lines')::jsonb,'[]'::jsonb))->>'line_count';
select (replace_script_v2(:'pid',current_setting('b.lines')::jsonb,'[]'::jsonb))->>'line_count';
select (replace_script_v2(:'pid',current_setting('b.lines')::jsonb,'[]'::jsonb))->>'line_count';
select (replace_script_v2(:'pid',current_setting('b.lines')::jsonb,'[]'::jsonb))->>'line_count';
