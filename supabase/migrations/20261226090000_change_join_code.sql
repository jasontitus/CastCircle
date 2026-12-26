-- The organizer can give a production a new join code, and removing somebody
-- who has joined does so in the same step.
--
-- Additive and idempotent. Needs 20261222120000. Installed builds go on
-- deleting cast rows directly, which leaves the code as it is. Nobody who is
-- in the cast is affected by a new code: access depends on their cast row.

begin;

-- Sets a code no production has and returns it. Only for the functions below.
create or replace function public.renew_join_code(p_production_id uuid)
returns text
language plpgsql
set search_path = public
as $$
declare
  chars constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  bytes bytea;
  new_code text;
begin
  loop
    -- The first six bytes of a version 4 uuid come from the secure generator,
    -- unlike random() in generate_join_code.
    bytes := uuid_send(gen_random_uuid());
    select string_agg(substr(chars, (get_byte(bytes, i) & 31) + 1, 1), ''
                      order by i)
    into new_code
    from generate_series(0, 5) as i;
    begin
      update public.productions set join_code = new_code
      where id = p_production_id;
      return new_code;
    exception when unique_violation then
      null;  -- taken; try another one
    end;
  end loop;
end;
$$;

create or replace function public.change_join_code(p_production_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null
     or not public.is_production_organizer(p_production_id, auth.uid()) then
    raise exception 'Only the production organizer may change the join code';
  end if;
  return public.renew_join_code(p_production_id);
end;
$$;

-- Removes one cast row. When it was the person's last one in the production,
-- the join code changes with it. A repeated call, after a lost reply, finds
-- nothing to remove and returns the code that is in force.
create or replace function public.remove_cast_member(
  p_production_id uuid,
  p_member_id uuid
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  member public.cast_members%rowtype;
  current_code text;
begin
  if caller is null
     or not public.is_production_organizer(p_production_id, caller) then
    raise exception 'Only the production organizer may remove cast members';
  end if;

  delete from public.cast_members cm
  where cm.id = p_member_id
    and cm.production_id = p_production_id
    and cm.user_id is distinct from caller
  returning cm.* into member;

  if member.id is not null and not exists (
    select 1 from public.cast_members cm
    where cm.production_id = p_production_id
      and cm.user_id = member.user_id
  ) then
    current_code := public.renew_join_code(p_production_id);
  else
    select p.join_code into current_code
    from public.productions p where p.id = p_production_id;
  end if;
  return json_build_object(
    'removed', member.id is not null,
    'join_code', current_code
  );
end;
$$;

revoke all on function public.renew_join_code(uuid)
  from public, anon, authenticated;
revoke all on function public.change_join_code(uuid)
  from public, anon, authenticated;
revoke all on function public.remove_cast_member(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.change_join_code(uuid) to authenticated;
grant execute on function public.remove_cast_member(uuid, uuid)
  to authenticated;

commit;

-- PostgREST caches function signatures.
notify pgrst, 'reload schema';
