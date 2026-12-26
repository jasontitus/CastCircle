# Open decisions

Product/UX questions that are **waiting on Jason**, not on implementation.
Each entry states the choice, why it's open, and what shipping it would
cost — so picking one is a sentence, not a research project.

Add here instead of re-asking mid-task; revisit when a related area is
already being worked on.

---

## 1. ~~Script editor: compact review view, or full editor?~~ — B shipped 2026-12-22

Phone and tablet now share one full line editor. Reopen if the import's review
sheet should look the same.

**Opened:** 2026-08-14 (during the OCR walk-through work)

The import's **Review OCR** sheet and the **script editor's** line-edit
sheet now offer the same four actions (Prev · Remove · Looks right ·
Next) over their flagged lines, but they still *look* different:

| | Review sheet (import) | Editor sheet (post-import) |
|---|---|---|
| Page + highlight | yes | yes |
| Text | one compact editable field | full editor |
| Also present | — | character dropdown, line-type menu, Split, Save |

Jason's note: "I still get a very different UI on edit script."

**Options**

- **A — Make the editor sheet compact**, matching the review sheet, with
  the advanced controls (character, line type, split) behind a
  "More…" disclosure. One mental model for cleaning up OCR; costs a
  round-trip whenever the advanced controls *are* what's needed.
- **B — Keep the full editor**, consistent action buttons only (today's
  state). Nothing to build; the visual difference stays.
- **C — Compact by default, remembered per user** — a toggle in the
  sheet ("simple / full"). Most flexible, most surface area.

**Note:** the post-import editor is the far more common cleanup path (the
review screen only exists during an import), so whichever wins should be
optimised for repeat visits, not first use.

---

## 2. ACT II scene segmentation

**Opened:** 2026-08-01 · **Still open**

Act II of the P&P scan parses as ONE 589-line scene (~40% of the play)
because its transitions are phrased differently from Act I's — e.g.
"(They are now outside.)" instead of a named-location shift. Rehearsal
therefore offers a marathon scene with no way to pick a chunk.

**Options**

- **A — Teach the transition detector Act II's phrasings** (bounded work;
  the parser corpus + scene-partition tests guard against regressions).
- **B — Manual scene splitting in the scene editor** (exists already;
  the organiser does it by hand once, and it now syncs to the cloud).
- **C — Leave it** — one long scene is survivable if rehearsal always
  resumes where you left off.

---

## 3. ~~Firebase App Check enforcement~~ — DECIDED 2026-08-14: no

Jason: "Let's not do Firebase app check." Not revisiting unless real
backend traffic moves onto Firebase.

Why it was the right call: Play Integrity requires Google Play Services,
which would break the Fire-tablet path (`docs/FIRE_TABLET.md`) and
direct-installed builds — and App Check protects Firestore / Storage /
Functions / Auth, none of which this app uses (auth, data, and audio all
live in Supabase). Firebase here is analytics + Crashlytics +
Performance only, which App Check enforcement doesn't gate anyway.

**Still worth finishing (not App Check):** the API-key restrictions that
actually close the review finding. The iOS key is already restricted to
bundle id `com.tiltastech.castcircle`. The Android key needs its
fingerprints before restricting, or Play-installed builds lose telemetry:

- upload key SHA-1 `22:F4:9D:A5:55:E5:BF:AB:44:A7:35:96:18:A4:F6:DE:0B:69:93:E9`
- debug key SHA-1 `06:EC:C4:36:1D:0E:27:9C:13:D0:FC:D5:02:4D:2B:B7:F6:9D:1C:88`
- **missing:** the Play App Signing SHA-1 (Play Console → Test and
  release → Setup → App integrity). Google re-signs the AAB, so
  Play-delivered builds present that cert, not the upload one.

Once that SHA-1 is in hand this is a two-minute `gcloud services
api-keys update` — no App Check involved.

---

## 4. Public beta: first-run and feedback questions

**Opened:** 2026-10-10 (new-user-flow + feedback pass before publishing the
beta to theatre-group sites)

Things that pass turned up and deliberately did **not** decide.

### 4a. Invitees who don't have the app yet — iOS DECIDED 2026-10-10, Android open

**Decided (A, iOS):** every invitation now says where to get the app
*before* the join link — "New to CastCircle? Get the app first (iPhone &
iPad beta): https://testflight.apple.com/join/Er9SWauJ". One wording, in
`lib/core/invite_text.dart`, used by all invite/share/reminder paths; the
link is `AppConstants.iosBetaUrl`. `docs/index.html` and `docs/support.html`
carry the same link.

**Still open:**
- **Android.** There is no public link in the invitation for an Android
  castmate (the message says "iPhone & iPad beta" rather than implying the
  link works for them). Needs the Play closed-testing opt-in URL; then it is
  one more line in `InviteText.installStep`.
- **The join link is still `castcircle://`**, which mail and chat apps often
  don't make tappable. The six-character code underneath is the fallback.
  The proper fix is the https landing page in
  `docs/INVITE_ONBOARDING_PLAN.md` (M2).

### 4b. Sign-in screen opens on "Sign In", not "Create account"

A first-time user's primary button is Sign In; creating an account is a text
link under it. Softened in this pass (a failed sign-in now points at "Create
an account", and a sign-up for an existing address says so instead of
sending them to wait for an email that never comes) but the default is
unchanged.

- **A — Default to Create account on a fresh install** (no prior session on
  the device). Better for new testers; a reinstalling tester has to flip it.
- **B — Keep Sign In first** (today).
- **C — Two equal buttons**, no default mode.

### 4c. ~~Account deletion is promised but not built~~ — DECIDED 2026-10-10: built

Settings → Account → Delete Account. How it works and what to check are in
`docs/RELEASING.md` § Account deletion. Left open by it:

- **Leftover audio needs a human.** When the app can't finish removing a
  deleted account's files, their names wait in `deleted_account_objects`
  and nothing sweeps them. The privacy policy now says "we remove the
  remaining files ourselves". Options: a scheduled Edge Function with the
  service key (the right answer), or a monthly look at the table.
- **An organizer deleting their account deletes the production for the
  whole cast.** The screen names each production and says so. Alternative:
  require handing the production to another member first (needs an
  ownership-transfer feature that doesn't exist).
- **A deletion nobody could confirm can leave data on the device.** If the
  delete request was sent but never answered, and the session then expires
  before the app can ask the server what happened, the app does not clear
  the device on a guess (the local copy may be the only copy of work that
  was never uploaded). The account's local productions then sit unreachable
  in its namespace until the app is removed. Narrow, and deliberate.
- **Other people's rosters lose the slot.** Deleting an account removes its
  `cast_members` rows in productions other people organize (the same as
  "leave"), so the organizer's "Hamlet → Ann" assignment disappears rather
  than reverting to an unclaimed invitation.
- **Google Play asks for a web address where a user can request deletion**
  without the app. `docs/support.html` says to email; a dedicated page may
  be wanted for the Data safety form.

### 4d. ~~Privacy policy doesn't mention analytics or crash reporting~~ — DONE 2026-10-10, check the wording

The adversarial review of the public pages found more than this one gap, so
`docs/privacy-policy.html`, `docs/support.html` and `docs/index.html` were
rewritten to match the code: Firebase usage data and crash reports are
disclosed; "all speech recognition runs on your device" became "on your
device where it's supported, otherwise Apple processes it"
(`AppleSttPlugin.swift` only requires on-device when the device supports
it); "encrypted storage" became "your device's own encryption"; OCR names
PaddleOCR; cast contact details and the Firebase/Supabase/Apple processors
are listed; "your scripts and voice never leave your phone" is gone from the
landing page. Analytics events no longer send the character name (B).

Still yours to decide:
- **An analytics opt-out** in Settings (C) — not built.
- **Speech recognition:** refuse to listen when on-device isn't supported,
  so the stronger claim becomes true again? Today it silently uses Apple's
  servers, with script lines passed as recognition hints.
- **Under-13s.** The policy says the app is not directed at children under
  13, but there is no age gate and youth theatre is a likely audience;
  organizers can enter minors' names and contact details.
- **Store listings.** The Play Data safety form and App Store privacy
  labels should say the same things the policy now does.

### 4e. Knowing a report arrived

Feedback lands in `debug_reports`; nothing pings anyone. Options: a
Supabase database webhook → email/Slack on insert, or a daily look at the
query in `docs/RELEASING.md` § Beta feedback.

### 4f. No password reset

There is no "forgot password" anywhere in the app. A returning tester who
forgets theirs is told to tap "Trouble signing in?", which reaches you as
feedback. `auth.resetPasswordForEmail` would send a recovery link to
`site_url` (the web editor) — whether that page handles a recovery token is
untested, which is why this wasn't added blind.

### 4g. Things the 2026-10-10 reviews found in existing code (not fixed)

None of these are new; all were found while reviewing the beta changes and
left alone because fixing them blind was riskier than the beta shipping
with them.

- **Deleted productions may have left audio behind.** *(Cause fixed
  2026-12-27 by migration `20261222120000`, kept by `20261227120000`; both
  still have to be applied. Audio left behind before then is still there, so
  the one-off look below is still wanted.)* The Storage API only
  removes objects the caller may also *read*; once `delete_production` has
  removed the production row, the organizer can no longer read its objects,
  so the cleanup's delete matches nothing — and the client acknowledges the
  queue row anyway (`supabase_service.dart` `flushRecordingCleanup`;
  `complete_recording_cleanup` does not check the object is gone). Shown on
  a local Postgres with the real policies; **not confirmed against the live
  Storage API.** Worth a one-off look at the `recordings` bucket for objects
  whose production no longer exists (a production read — needs a go-ahead),
  and then a fix to the SELECT policy and the acknowledgement.
- **A deleted production's id can be re-created by anyone who knows it**
  (`create_production` accepts a caller-chosen id), which makes them its
  "organizer" for the purposes of the storage policies — and so able to
  read any audio left under that id by the bullet above.
- **A guest can invite people to a production the server has never seen.**
  The join code is generated locally; the invitee installs, signs up and
  gets "not found".
- **Signed-in users can upload debug reports of any size and number**; the
  guest path is now bounded, the account path is not.
- **The diagnostic log survives sign-out**, so on a shared device the next
  person can read (and attach) the previous user's log. It is cleared on
  account deletion. Clearing on sign-out would also throw away the evidence
  for "I signed out and back in and it still doesn't work".
- **Local production rows are keyed by production id alone.** Two accounts
  on one device that are in the same production share its local rows, so
  deleting one account (or one of them deleting the production locally)
  removes the other's local takes for it.
- **The TestFlight link is compiled into the app** (`AppConstants.iosBetaUrl`).
  If the public link is rotated or fills up, shipped builds keep sending
  the old one; a redirect on a domain you control would fix that.
- **The developer log screen's crash-test menu ships in release builds**
  (Settings → Debug Log). It is behind sign-in again as of 2026-10-10, but
  any tester can still trigger a test crash.
- **The guest-feedback cap is one global bucket** (applied to production
  2026-10-10). Anyone with the app's public key can use it up — 30 rows an
  hour, in one request — and keep real guests on the email fallback for as
  long as they keep it up. It bounds storage, not abuse. The stronger
  version is a per-sender sub-cap keyed on the gateway's client-IP header,
  which means storing a hash of the address with each guest row: a privacy
  trade and a second migration, so it is yours to call.
- **`delete_production` takes a table lock on `storage.objects`** that
  stalls every upload while held. An organizer can create and delete
  productions in a loop to hold it most of the time. The new account
  deletion deliberately does not take that lock (see its migration).

---

## 5. Found while fixing the demo (2026-10-10), not fixed

### 5a. "re-" words are spoken "ray" in every script, not only the demo

The iOS pronunciation dictionary knows a hyphenated word only if the whole
hyphenated form is listed ("re-enter" is; "re-deliver" is not). Otherwise it
speaks the parts, and "re" on its own is the musical note. The demo was fixed
by spelling ("redeliver"); a user's own script still gets "ray". The fix
belongs in `ios/Runner/MisakiVendored/English/EnglishG2P.swift`: when a
hyphenated word is not listed, try it without the hyphen before falling back
to its parts. Not done because there is no Mac harness for that code and it
should not be changed blind. Android uses a different voice engine; not
checked.

### 5b. Ophelia's last speech has spellings the voice may stumble on

"o'erthrown", "Th'expectancy", "Th'observ'd", "unmatch'd", "T'have" are not
in the pronunciation dictionary, so they go to its guesser. Nobody has
listened to that speech. If it sounds wrong, the choices are modern spellings
(Folger prints "observed", "unmatched"; MIT prints "The expectancy",
"To have") or fixing the guesser. "honour'd" and "compos'd" earlier in the
scene come out right (checked from clips generated on the phone).

### 5c. Gutenberg direction markup in a user's own import

Importing a Gutenberg play shows `[_Exit._]` with its underscores, and a
direction inside a speech (`[_Aside._]`) stays in the line's text; the full
Hamlet has 40 such lines. Not spoken and not scored, only displayed. The demo
is cleaned by its generator; the importer is unchanged.

### 5d. Loading the demo again detaches its recordings

Each load re-imports the script with new line ids, and recordings are stored
against line ids. Recordings made in the demo are no longer attached after
"Try the demo" is used a second time. Read from the code, not run.

### 5e. "Are you fair?" scored 33% on the phone and nobody knows why

The same take replayed through Apple's recognizer on the Mac comes back as
"Are you fair", a full match. On the phone the first result was three
characters long and the score never moved off 33% before the timeout. So
either the phone's recognizer stalled after one word, or something between
it and the score changed the words (the learned per-actor corrections are
the suspect: they are learned from other lines and applied to every line).
Not investigated. Separately, with a 70% pass mark a three-word line fails
on one misheard word, which is a product choice.
