-- ============================================================
-- One way to delete an account (2026-12-27)
--
-- 20261010130000 and 20261222120000 were written side by side, and each
-- brought its own account deletion. Applied one after the other, the second
-- replaced the policy the first depends on. This settles it:
--
--   * delete_my_account() / complete_account_deletion() stay. The account and
--     its rows go in one transaction, and the audio afterwards.
--   * account_deletion_impact(), prepare_account_deletion() and
--     delete_account() go. They removed the data and the audio first and the
--     account last, so anything that failed in between left a live account
--     whose cast's audio was already destroyed. No released build calls them.
--   * "Members read recording objects" allows what either version allowed.
--     Without the deleted-account part, Storage would skip a castmate's file in
--     a deleted production and report no error, leaving the audio behind.
--
-- Apply after both. CLIENT COMPATIBILITY: nothing released uses what is
-- dropped; delete_my_account() answers as before.
-- ============================================================

begin;

drop function if exists public.account_deletion_impact();
drop function if exists public.prepare_account_deletion();
drop function if exists public.delete_account();

-- Storage deletes with RETURNING, so whoever may delete a file must be able to
-- read it: members, the uploader, whoever was given it to clean up, and a
-- deleted account for the files on its own list.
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
      or owner_id::text = auth.uid()::text
      or public.is_recording_cleanup_request(name, auth.uid())
      or public.is_deleted_account_object(id, owner_id::text, auth.uid())
    )
  );

-- As in 20261010130000, plus the script locks that 20261222120000 introduced.
create or replace function public.delete_my_account()
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller uuid := auth.uid();
  listed_at timestamptz;
  organized uuid;
  names json;
begin
  if caller is null then
    raise exception 'Sign in to delete your account';
  end if;

  if exists (select 1 from auth.users u where u.id = caller) then
    -- Script saves lock the script, then the production row. Take the locks
    -- in the same order, or a save under way and this deletion each wait for
    -- the other. In id order, so two deletions cannot do so either.
    for organized in
      select p.id from public.productions p
      where p.organizer_id = caller order by p.id
    loop
      perform public.lock_production_script(organized, true);
    end loop;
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

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

commit;

-- PostgREST caches function signatures.
notify pgrst, 'reload schema';
