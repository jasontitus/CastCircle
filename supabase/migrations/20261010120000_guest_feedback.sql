-- ============================================================
-- Guest feedback (2026-10-10)
--
-- The app is usable without an account ("Continue without account"), and
-- during the public beta those guests are the newest users — the ones whose
-- feedback says the most about the first-run experience. Until now only a
-- signed-in user could write to debug_reports ("Users insert own debug
-- reports": user_id = auth.uid()), so a guest's in-app feedback was refused
-- and the app fell back to asking them to email it.
--
-- This lets the anon role INSERT feedback rows, and nothing else:
--   * insert only, and only six columns — anon holds no other privilege on
--     the table, so nothing here is readable with the publishable key (the
--     2026-07-03 lockdown stays intact) and created_at cannot be supplied;
--   * only rows shaped like app feedback: no user_id, label = 'feedback',
--     bounded in BYTES;
--   * capped per hour and per day across all guests, because the
--     publishable key ships in the app binary and anyone can post with it.
--
-- What the cap costs: whoever posts 30 rows an hour (one request can carry
-- them all) can keep real guests on the email fallback. That is the trade for not letting the same
-- person fill the database; the app says "not sent" and offers email. The
-- worst case stored is 200 rows x 120 kB = 24 MB a day.
--
-- CLIENT COMPATIBILITY: additive. Builds that predate the in-app feedback
-- form never insert as anon; signed-in uploads are untouched.
-- ============================================================

-- Counts recent guest rows for the policy below. SECURITY DEFINER because
-- the anon role cannot read debug_reports (by design).
--
-- VOLATILE, and serialized by an advisory lock: a STABLE function is
-- evaluated against the statement's snapshot, so one multi-row INSERT (a
-- JSON array through the REST API) would pass every row against the same
-- count and sail through the cap. VOLATILE sees the rows the statement has
-- already inserted; the lock makes concurrent requests take turns.
create or replace function public.guest_feedback_under_limit()
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  last_hour integer;
  last_day integer;
begin
  perform pg_advisory_xact_lock(hashtext('public.guest_feedback_under_limit'));
  select count(*) filter (where created_at > now() - interval '1 hour'),
         count(*)
  into last_hour, last_day
  from public.debug_reports
  where user_id is null
    and created_at > now() - interval '1 day';
  return last_hour < 30 and last_day < 200;
end;
$$;

revoke all on function public.guest_feedback_under_limit()
  from public, authenticated;
grant execute on function public.guest_feedback_under_limit() to anon;

-- Only guest rows, so signed-in uploads never slow the count down.
create index if not exists idx_debug_reports_guest_created_at
  on public.debug_reports (created_at desc)
  where user_id is null;

-- Supabase grants anon everything on public tables and leaves RLS as the
-- only barrier. Take it all back and hand over exactly the columns the app
-- sends. `id` is included so a retry of the same report is a duplicate-key
-- error instead of a second row; created_at is not, so it is always now().
revoke all on table public.debug_reports from anon;
grant insert (id, user_id, user_email, label, content, entry_count)
  on public.debug_reports to anon;

drop policy if exists "Guests insert feedback" on public.debug_reports;
create policy "Guests insert feedback"
  on public.debug_reports for insert
  to anon
  with check (
    user_id is null
    and label = 'feedback'
    -- FeedbackService.maxContentBytes is 100,000; this leaves headroom.
    and octet_length(content) <= 120000
    and (user_email is null or octet_length(user_email) <= 320)
    and entry_count between 0 and 500
    -- Belt and braces with the column grant: the cap counts by created_at.
    and created_at = now()
    and public.guest_feedback_under_limit()
  );
