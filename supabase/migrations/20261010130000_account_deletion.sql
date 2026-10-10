-- ============================================================
-- In-app account deletion (2026-10-10)
--
-- The privacy policy and support page have always said an account can be
-- deleted from inside the app; nothing implemented it (Settings offered only
-- Sign Out), and Apple requires it of any app that creates accounts
-- (App Review 5.1.1(v)).
--
-- delete_my_account() removes, in ONE transaction — it either all happens
-- or nothing changes:
--   * every production the caller organizes, with its cast, script and
--     recording rows (the same relational cascade as delete_production);
--   * the caller's recordings and memberships in other people's productions;
--   * the caller's feedback / debug reports and join-code attempts;
--   * the auth user, which cascades the profile and the auth sessions.
--
-- AUDIO FILES. A stored file can only be removed through the Storage API,
-- not from SQL, so it cannot be part of that transaction. The order is
-- therefore: commit the deletion FIRST, and record every file that now has
-- to go in deleted_account_objects. The client — whose token stays valid for
-- a while after the user row is gone — removes them through the Storage API
-- and calls complete_account_deletion(), which forgets each name only once
-- the object is really gone.
--
-- An earlier draft removed the files first and deleted the account second.
-- Review rejected it: any failure in between left a live account whose
-- cast's audio was already destroyed, and a cast-mate could veto the
-- deletion forever by uploading during it.
--
-- What this does NOT guarantee: if the client never finishes (app killed,
-- network lost, token expired), the names stay in deleted_account_objects
-- and the files stay stored until someone removes them with the service
-- role. That table is the to-do list; docs/RELEASING.md says how to work it.
--
-- CLIENT COMPATIBILITY: additive. Earlier builds call none of these
-- functions. The storage policies only widen (see below).
-- ============================================================

begin;

-- Files that outlived the account they belonged to. No foreign key to
-- auth.users: the whole point is to survive that row.
create table if not exists public.deleted_account_objects (
  user_id uuid not null,
  object_name text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, object_name)
);
alter table public.deleted_account_objects enable row level security;
revoke all on table public.deleted_account_objects from anon, authenticated;

-- True when the object is on the caller's own post-deletion list. The
-- auth.uid() comparison stops it being used to probe someone else's list.
-- The created_at comparison ties the entry to the object that existed when
-- the account was deleted: if that object is removed and someone later
-- stores a new one under the same name, the old entry is no claim on it.
create or replace function public.is_deleted_account_object(
  p_object_name text,
  p_object_created_at timestamptz,
  p_user_id uuid
)
returns boolean
language sql
security definer
stable
set search_path = ''
as $$
  select exists (
    select 1 from public.deleted_account_objects pending
    where p_user_id = auth.uid()
      and pending.user_id = p_user_id
      and pending.object_name = p_object_name
      and p_object_created_at <= pending.created_at
  );
$$;

-- The Storage API deletes with DELETE ... RETURNING, which Postgres applies
-- only to rows the caller may also SELECT, so the deleted account's list is
-- added to both policies. Nothing else about either policy changes.
--
-- (Found while writing this, NOT fixed here: an object queued by
-- delete_production passes the DELETE policy but not the SELECT one once
-- its production row is gone, so on a local Postgres that cleanup's DELETE
-- matched nothing while the client acknowledged it as done. Unconfirmed
-- against the live Storage API — see docs/OPEN_DECISIONS.md 4c.)
drop policy if exists "Members read recording objects" on storage.objects;
create policy "Members read recording objects"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'recordings'
    and (
      public.is_production_member(
        public.recording_object_production(name), auth.uid())
      or public.is_production_organizer(
        public.recording_object_production(name), auth.uid())
      or public.is_deleted_account_object(name, created_at, auth.uid())
    )
  );

drop policy if exists "Owners delete recording objects" on storage.objects;
create policy "Owners delete recording objects"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'recordings'
    and (
      owner_id::text = auth.uid()::text
      or public.is_production_organizer(
        public.recording_object_production(name), auth.uid())
      or public.is_recording_cleanup_request(name, auth.uid())
      or public.is_deleted_account_object(name, created_at, auth.uid())
    )
  );

-- Every recordings object that goes with p_user_id's account: what they
-- uploaded, everything in productions they organize (cast-mates' takes
-- included — those productions are deleted with the account), and what they
-- had queued for cleanup. A queued name counts only if the object is theirs
-- or its production is gone: a stale queue row must not become a claim on a
-- take someone else has since stored under that name. Internal: no role may
-- call it.
create or replace function public.account_deletion_objects(p_user_id uuid)
returns setof text
language sql
stable
security definer
set search_path = ''
as $$
  select object.name
  from storage.objects object
  where object.bucket_id = 'recordings'
    and (
      object.owner_id::text = p_user_id::text
      or exists (
        select 1 from public.productions p
        where p.organizer_id = p_user_id
          and p.id = public.recording_object_production(object.name)
      )
      or (
        exists (
          select 1 from public.recording_object_cleanup cleanup
          where cleanup.requested_by = p_user_id
            and cleanup.object_name = object.name
        )
        and not exists (
          select 1 from public.productions p
          where p.id = public.recording_object_production(object.name)
        )
      )
    );
$$;

-- Delete the caller's account. Returns {"deleted": true, "objects": [...]}
-- where objects are the stored files the client must now remove. Calling it
-- again after it succeeded (a lost response, a retry) returns the same
-- shape with whatever is still on the list.
create or replace function public.delete_my_account()
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller uuid := auth.uid();
  names json;
begin
  if caller is null then
    raise exception 'Sign in to delete your account';
  end if;

  if exists (select 1 from auth.users u where u.id = caller) then
    -- Hold the caller's productions for the rest of the transaction.
    perform 1 from public.productions p
      where p.organizer_id = caller
      for update;
    -- Deliberately NO `lock table storage.objects` here, unlike
    -- delete_production. That lock stalls every upload in the project while
    -- it is held, and this function can be made to fail after taking it (a
    -- second session creating a production makes the final delete hit its
    -- foreign key), so any signed-up account could hold it in a loop. The
    -- cost of not locking: an upload that commits between the list below
    -- and the membership deletes is on nobody's list. docs/RELEASING.md has
    -- the sweep that finds those (and the Storage service could let one
    -- through even with the lock).

    -- clock_timestamp(), not now(): the moment of listing, so not earlier
    -- than the creation of any object listed (see
    -- is_deleted_account_object).
    insert into public.deleted_account_objects
      (user_id, object_name, created_at)
    select caller, object_name, clock_timestamp()
    from public.account_deletion_objects(caller) as object_name
    on conflict (user_id, object_name) do nothing;

    -- Before the productions go: the archive has no foreign key, and holds
    -- cast-mates' names and contact details for these productions.
    delete from public.cast_members_duplicate_archive archived
      where archived.user_id = caller
         or archived.production_id in (
           select p.id from public.productions p where p.organizer_id = caller
         );
    delete from public.productions p where p.organizer_id = caller;
    delete from public.recordings r where r.user_id = caller;
    delete from public.cast_members cm where cm.user_id = caller;
    delete from public.debug_reports report where report.user_id = caller;
    delete from public.join_code_attempts attempt
      where attempt.user_id = caller;

    -- Cascades profiles, recording_object_cleanup and the auth schema's own
    -- rows (identities, sessions, refresh tokens). Any table that still
    -- references the user without ON DELETE CASCADE fails here and rolls
    -- the whole deletion back, list included.
    delete from auth.users u where u.id = caller;
  end if;

  select coalesce(json_agg(pending.object_name order by pending.object_name),
                  '[]'::json)
  into names
  from public.deleted_account_objects pending
  where pending.user_id = caller;
  return json_build_object('deleted', true, 'objects', names);
end;
$$;

-- Forget every listed object that is really gone, and return what is not:
-- {"remaining": [...]}. The client calls this after the Storage API; a name
-- only leaves the list when storage.objects no longer has it.
create or replace function public.complete_account_deletion()
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller uuid := auth.uid();
  names json;
begin
  if caller is null then
    raise exception 'Sign in to finish deleting your account';
  end if;

  delete from public.deleted_account_objects pending
  where pending.user_id = caller
    and not exists (
      select 1 from storage.objects object
      where object.bucket_id = 'recordings'
        and object.name = pending.object_name
        and object.created_at <= pending.created_at
    );

  select coalesce(json_agg(pending.object_name order by pending.object_name),
                  '[]'::json)
  into names
  from public.deleted_account_objects pending
  where pending.user_id = caller;
  return json_build_object('remaining', names);
end;
$$;

revoke all on function public.account_deletion_objects(uuid)
  from public, anon, authenticated;
revoke all on function public.is_deleted_account_object(
  text, timestamptz, uuid
) from public, anon;
revoke all on function public.delete_my_account() from public, anon;
revoke all on function public.complete_account_deletion() from public, anon;
-- Policies run as the querying role, so it needs EXECUTE on the helper.
grant execute on function public.is_deleted_account_object(
  text, timestamptz, uuid
) to authenticated;
grant execute on function public.delete_my_account() to authenticated;
grant execute on function public.complete_account_deletion() to authenticated;

commit;
