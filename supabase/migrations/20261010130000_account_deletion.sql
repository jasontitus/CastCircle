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
-- A row names one stored object by its storage id and the owner it had when
-- listed, not just by path: the entry is a licence to remove THAT object,
-- and must not carry over to whatever is stored under the same path later.
create table if not exists public.deleted_account_objects (
  user_id uuid not null,
  object_name text not null,
  object_id uuid not null,
  object_owner text,
  created_at timestamptz not null default now(),
  primary key (user_id, object_name)
);
alter table public.deleted_account_objects enable row level security;
revoke all on table public.deleted_account_objects from anon, authenticated;

-- One row per deleted account: when it was deleted and which productions
-- went with it. complete_account_deletion() uses it to pick up a recording
-- that was committed in the instant the deletion ran and so missed the
-- list. Opaque ids only; removed once the account's files are all gone.
create table if not exists public.deleted_accounts (
  user_id uuid primary key,
  deleted_at timestamptz not null,
  production_ids uuid[] not null default '{}'
);
alter table public.deleted_accounts enable row level security;
revoke all on table public.deleted_accounts from anon, authenticated;

-- True when this exact object is on the caller's own post-deletion list:
-- same storage id, and still owned by whoever owned it when it was listed
-- (an overwrite keeps the id but changes the owner). The auth.uid()
-- comparison stops it being used to probe someone else's list.
create or replace function public.is_deleted_account_object(
  p_object_id uuid,
  p_object_owner text,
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
      and pending.object_id = p_object_id
      and pending.object_owner is not distinct from p_object_owner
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
      or public.is_deleted_account_object(id, owner_id::text, auth.uid())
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
      or public.is_deleted_account_object(id, owner_id::text, auth.uid())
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
returns table (object_id uuid, object_name text, object_owner text)
language sql
stable
security definer
set search_path = ''
as $$
  select object.id, object.name, object.owner_id::text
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
  listed_at timestamptz;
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
    -- foreign key), so any signed-up account could hold it in a loop.
    --
    -- Without it, an upload can commit between the list below and the end
    -- of this transaction. So the deletion is recorded in deleted_accounts,
    -- and complete_account_deletion() — which the client calls afterwards,
    -- when the memberships that authorize uploads are gone for good — adds
    -- any such straggler to the list before answering.
    listed_at := clock_timestamp();
    insert into public.deleted_accounts (user_id, deleted_at, production_ids)
    values (
      caller,
      listed_at,
      coalesce(
        (select array_agg(p.id) from public.productions p
          where p.organizer_id = caller),
        '{}'
      )
    )
    on conflict (user_id) do nothing;

    insert into public.deleted_account_objects
      (user_id, object_name, object_id, object_owner, created_at)
    select caller, listed.object_name, listed.object_id, listed.object_owner,
           listed_at
    from public.account_deletion_objects(caller) as listed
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

  -- Stragglers: recordings that belong with the deleted account but were
  -- committed too late for delete_my_account's list — the caller's own
  -- uploads, or anything under a production that was deleted with the
  -- account. Only objects created by then (plus a few seconds for a
  -- transaction that was already open), and never under a production id
  -- that exists again: an id can be re-created by someone else, and what
  -- THEY store is not this account's.
  insert into public.deleted_account_objects
    (user_id, object_name, object_id, object_owner, created_at)
  select caller, object.name, object.id, object.owner_id::text,
         gone.deleted_at
  from public.deleted_accounts gone
  join storage.objects object on object.bucket_id = 'recordings'
  where gone.user_id = caller
    and object.created_at <= gone.deleted_at + interval '10 seconds'
    and (
      object.owner_id::text = caller::text
      or (
        public.recording_object_production(object.name)
          = any (gone.production_ids)
        and not exists (
          select 1 from public.productions p
          where p.id = public.recording_object_production(object.name)
        )
      )
    )
  on conflict (user_id, object_name) do nothing;

  -- Forget an entry once ITS object is gone (by id — something else may sit
  -- at that path by now).
  delete from public.deleted_account_objects pending
  where pending.user_id = caller
    and not exists (
      select 1 from storage.objects object
      where object.id = pending.object_id
    );

  -- Nothing left, and the window for stragglers is long past: forget that
  -- the account ever existed.
  delete from public.deleted_accounts gone
  where gone.user_id = caller
    and gone.deleted_at < now() - interval '1 minute'
    and not exists (
      select 1 from public.deleted_account_objects pending
      where pending.user_id = caller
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
  uuid, text, uuid
) from public, anon;
revoke all on function public.delete_my_account() from public, anon;
revoke all on function public.complete_account_deletion() from public, anon;
-- Policies run as the querying role, so it needs EXECUTE on the helper.
grant execute on function public.is_deleted_account_object(
  uuid, text, uuid
) to authenticated;
grant execute on function public.delete_my_account() to authenticated;
grant execute on function public.complete_account_deletion() to authenticated;

commit;
