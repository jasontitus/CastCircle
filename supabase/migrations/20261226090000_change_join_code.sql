-- The organizer can give a production a new join code, and removing somebody
-- who has joined does so in the same step.
--
-- Idempotent. Needs 20261222120000. Installed builds keep working and go on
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

-- Removes one cast row. When it was the last one of somebody who had joined,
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
  member_user uuid;
  current_code text;
begin
  if caller is null
     or not public.is_production_organizer(p_production_id, caller) then
    raise exception 'Only the production organizer may remove cast members';
  end if;

  -- They may be asking for another part right now, with the code they know.
  select cm.user_id into member_user
  from public.cast_members cm
  where cm.id = p_member_id and cm.production_id = p_production_id;
  if member_user is not null then
    perform public.lock_cast_membership(p_production_id, member_user);
  end if;

  delete from public.cast_members cm
  where cm.id = p_member_id
    and cm.production_id = p_production_id
    and cm.user_id is distinct from caller
  returning cm.* into member;

  if member.user_id is not null and not exists (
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

-- Unchanged from 20261222120000, except that both wait for a removal of the same
-- person before they look at the code.
create or replace function public.join_production(
  prod_id text,
  code text,
  char_name text default '',
  display_name text default ''
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  production_uuid uuid := prod_id::uuid;
  part text := coalesce(char_name, '');
  shown_name text := coalesce(display_name, '');
  member_id uuid;
begin
  if caller is null then
    raise exception 'Sign in to join a production';
  end if;
  perform public.require_account();
  -- Before the code is checked: a removal that is under way changes it.
  perform public.lock_cast_membership(production_uuid, caller);
  if not exists (
    select 1 from public.productions p
    where p.id = production_uuid and p.join_code = upper(code)
  ) then
    raise exception 'Invalid join code for this production';
  end if;

  -- Asking for the same part again, or for no part when already a member,
  -- returns the row that is there.
  select cm.id into member_id
  from public.cast_members cm
  where cm.production_id = production_uuid
    and cm.user_id = caller
    and (part = '' or coalesce(cm.character_name, '') = part)
  order by (coalesce(cm.character_name, '') = part) desc,
           cm.created_at, cm.id
  limit 1;
  if member_id is not null then
    return json_build_object('id', member_id);
  end if;

  -- Someone who joined before choosing a part gets it on the same row. The
  -- organizer's own row is left alone.
  update public.cast_members cm
  set character_name = part,
      display_name = coalesce(nullif(btrim(shown_name), ''), cm.display_name)
  where cm.production_id = production_uuid
    and cm.user_id = caller
    and cm.role <> 'organizer'
    and coalesce(cm.character_name, '') = ''
  returning cm.id into member_id;

  if member_id is null then
    insert into public.cast_members
      (production_id, user_id, character_name, display_name, role, joined_at)
    values (production_uuid, caller, part, shown_name, 'actor', now())
    returning id into member_id;
  end if;
  return json_build_object('id', member_id);
end;
$$;

create or replace function public.claim_cast_invitation(member_id text, code text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  invitation_id uuid := member_id::uuid;
  invitation public.cast_members%rowtype;
  replaced public.cast_members%rowtype;
begin
  if caller is null then
    raise exception 'Sign in to claim an invitation';
  end if;
  perform public.require_account();

  select cm.* into invitation
  from public.cast_members cm
  where cm.id = invitation_id;
  if not found then
    return 'already_claimed';
  end if;
  perform public.lock_cast_membership(invitation.production_id, caller);
  if not exists (
    select 1 from public.productions p
    where p.id = invitation.production_id and p.join_code = upper(code)
  ) then
    return 'invalid_code';
  end if;

  select cm.* into invitation
  from public.cast_members cm
  where cm.id = invitation_id
  for update;
  if not found then
    return 'already_claimed';
  end if;
  if invitation.user_id = caller then
    return 'claimed';
  end if;
  if invitation.user_id is not null then
    return 'already_claimed';
  end if;

  -- Fold in a row the caller already has for this part, and the placeholder
  -- left by joining without choosing one. The invitation's id survives because
  -- the claiming device stores it.
  for replaced in
    delete from public.cast_members cm
    where cm.production_id = invitation.production_id
      and cm.user_id = caller
      and (
        coalesce(cm.character_name, '') = coalesce(invitation.character_name, '')
        or (coalesce(cm.character_name, '') = '' and cm.role <> 'organizer')
      )
    returning cm.*
  loop
    if replaced.role = 'organizer' then
      invitation.role := 'organizer';
    end if;
    invitation.display_name := coalesce(
      nullif(btrim(invitation.display_name), ''), replaced.display_name, '');
    invitation.contact_info :=
      coalesce(invitation.contact_info, replaced.contact_info);
    invitation.joined_at := least(invitation.joined_at, replaced.joined_at);
  end loop;

  update public.cast_members cm
  set user_id = caller,
      role = invitation.role,
      display_name = invitation.display_name,
      contact_info = invitation.contact_info,
      joined_at = coalesce(invitation.joined_at, now())
  where cm.id = invitation_id;
  return 'claimed';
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
