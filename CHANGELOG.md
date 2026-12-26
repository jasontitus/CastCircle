# Changelog

All notable changes to **CastCircle** — the actor line-learning and rehearsal app
(on-device OCR, TTS, and STT; cloud sync for sharing recordings across a cast).

The marketing version has been `0.1.1` throughout the TestFlight beta, so releases
are identified by their **TestFlight build number**. Dates are UTC. Recent releases
are described in detail; older history is condensed from commit notes.

---

## 0.1.1+172 — 2026-12-26 (TestFlight)

**Server side:** `20261010130000`, `20261222120000`, `20261226090000` and
`20261227120000` were applied to production on 2026-12-26, and the web editor was
deployed.

`main` (the review of build 168) and the beta branch (builds 169 to 171) are
one again. Where both had built the same thing:
- **Account deletion** is the beta branch's: the account and its data go in one
  transaction, the audio afterwards. Main's version removed the audio first, so
  a failure in between left a live account without its recordings. Migration
  `20261227120000` drops its functions and restores the storage rule that the
  kept version needs.
- Deleting an account on a device that someone else also uses keeps the other
  person's takes and changes in a production they shared.
- **Quiet speakers**: main's level detector on Android, the beta branch's on
  iPhone. Not yet run together on a device.
- **Rehearsal recording** is main's rewrite; it replaces the fix of build 171
  for lines that are left early.
- Signing out while a deletion is unconfirmed first asks the server what
  happened. If the session ends while the app checks this at launch, the
  sign-in page says that the deletion could not be confirmed, not that
  everything is still here.
- **Invitations** have one wording: where to get the app, the join code, then
  the link. They also say when somebody is invited as an understudy.

Fixes from the full review of build 168. What was done for each finding is in
[docs/reviews/2026-12-22-build-168/STATUS.md](docs/reviews/2026-12-22-build-168/STATUS.md).

### Security
- **Removing somebody who has joined changes the join code** in the same step,
  in the app and in the web editor, so the old code no longer lets them back
  in. The app can keep the old code if you choose so, and "Change code" gives a
  new one at any time. People who are in the cast are not affected.
- Asking for a part at the very moment of being removed no longer keeps
  somebody in the cast.
- Withdrawing an invitation says that the person still knows the join code, and
  that "Change code" shuts them out.
- Apps and web pages can no longer write productions and recordings directly.
  Everything goes through functions that check who is asking, and a new
  function is closed to everyone until it is opened on purpose.
- A sign-in that outlives its deleted account is refused.
- Two people can no longer overwrite each other's script: a save says which
  version it started from, and is refused when that is not the newest.
- Deleting a production really removes its audio. Before, the server could keep
  the files while the app believed they were gone. Audio left behind earlier is
  still there (`docs/OPEN_DECISIONS.md` 4g).
- Web editor: signing out leaves no email and password in the form.

### Script import
Many speeches went to the wrong character, or were missing, without a message.
Among the sample scripts, single fixes took Candida from 299 to 667 speeches and
Tartuffe from 605 to 675.
- **More names are found**: with a title (MRS. BENNET, REV. COLE, Lady
  Bracknell), a number, hyphen, apostrophe or accent (SOLDIER 1, MAN #2,
  O'BRIEN, JOSÉ), initials, in italics, without a vowel (FLYNN, LYNCH), and
  STAGE MANAGER, NARRATOR, PROLOGUE and EPILOGUE when they have lines.
- A name is also found when a direction stands behind it ("MORELL (amused). Ah"),
  when it stands alone on its line, or when a line break cuts it off.
- Similar names stay apart: LADY MONTAGUE and MONTAGUE, SECOND MAN and SECOND
  WOMAN, MARIO and MARIA.
- A speech goes on after an entrance, a direction, a scene shift or a page break
  with the act printed on top, and ends with the act. No line of it is dropped,
  also not short ones or those in Cyrillic or Greek.
- A direction that wraps stays in one piece, and a speech before a wrapped scene
  shift is no longer there twice.
- ACT ONE, FIRST ACT and SCENE ONE are headings, and a spoken prologue is kept.
- Scanned scripts: page headers and handwritten notes are told apart from the
  names of the speakers. Tried with made-up pages only, not with a scan on a
  device.
- Scanned scripts: confirming the last marked line no longer closes the review
  and loses the corrections.
- Scripts with tabs after the names no longer come out empty, and long runs of
  spaces no longer keep the import busy for many seconds.

A script that is already imported stays as it is. Importing it again brings the
better result; see the next section for what happens to its recordings.

### Scripts and recordings are kept
- Load scripts and recordings completely, whatever the server's row limit, and
  never store or share a partial script.
- Save edits even when the editor is left at once, and keep sending them until
  the cast has them. Ask before replacing a newer version from another device,
  and before removing lines that someone has recorded.
- Keep line identities on re-import, so recordings stay attached, also when only
  the name of the character was read differently. Not every line can be matched;
  the app asks before a recorded one is removed.
- Importing the right script after a wrong one keeps the cast's recordings.
- A line that resembles a deleted one no longer gets its recording.
- iPhone: closing, jumping or pausing on your own line no longer leaves the
  recorder open, which lost later takes or filed them under another line.
- "Save your performance" keeps existing takes unless you choose to replace
  them. The studio stops and saves before moving on, and offers Keep new or
  Keep old after a re-record.
- Everything saved after signing in belongs to that account. Takes the cast has
  stay deleted once you delete them, including when you are offline.
- The cast hears the take you chose. Keeping the old take, or deleting a new
  one, now also counts when the app closes or the connection drops during the
  upload.
- A take recorded on a phone whose clock is wrong is sent, or you are told why
  not. Before, it was marked as shared while nobody else got it.
- On a shared device, script edits that a castmate made are no longer sent to
  the cast as the organizer's. The organizer is asked first.
- Importing a very different script over a long one no longer freezes the app.
- An edit made in the web editor no longer removes the links to the PDF pages
  and the scan warnings in the app.
- An import or edit that could not be stored is no longer half there: a failed
  import brings the old script back, and an unsaved edit is still there after
  opening another production.
- Uploading no longer gets stuck when the phone's storage is full.
- When many takes cannot be sent, one message says how many. New recordings and
  deletions no longer wait for a long first sync.
- A take that was replaced by a newer one from another device is labelled so and
  no longer counts as "not shared yet".
- Takes that castmates recorded while the app was in the background or offline
  arrive when you come back, and a request that is never answered no longer
  stops syncing until a restart.
- Sharing a production also sends the lines, voice settings and dialect from
  before it was shared.
- Castmates also get changed scenes, stage directions and line types, and a
  script the director cut to less than half.
- Opening a production again from Home looks for changes made elsewhere, and the
  menu of its card fetches a script that is only online.
- Script text no longer ends up in the support log when saving fails.

### Rehearsal
- Rehearsal works without a microphone or speech recognition.
- New "Line?" prompt, and a setting for what happens when you go quiet.
- Undo for Restart, real buttons with screen reader names, text size control,
  and no clipped screens on small phones, in landscape or with large text.
- Android: microphone levels reach the app, and calls or unplugged headphones
  pause the scene.
- The next voice is prepared while a castmate's recording plays, and prepared
  audio is no longer thrown away on iPhone.
- The app says so when it cannot hear you: when the iPhone's microphone is
  refused, and when speech recognition keeps failing. Before, every line waited
  in vain. Allow the microphone in Settings and listening comes back.
- iPhone: connecting other headphones in the middle of a line no longer stops
  the listening, and a phone call no longer skips a line.
- The computer voice no longer starts just after Pause or Next.
- Android: starting a rehearsal right after closing another no longer leaves the
  new one deaf, and the memory of the voice model is really given back.
- Studio: a phone call ends the recording, saves what was said and tells you.
  Before, the red dot kept running while nothing was recorded.
- Studio: tapping Record or Next while a take is still loading works, and the
  Stop button no longer goes missing.
- Studio: recording right after listening to a take no longer picks up the old
  take. A microphone that cannot be opened is reported.
- Android: when the app's own voices are not loaded, it now prefers voices that
  work on the phone over those that need the internet.
- A take that could not be written is reported instead of silently missing, and
  large leftover files on iPhone are removed.

- A wrong short word no longer counts as right: "He is" passed for "I am".
- The rehearsal pauses while another page is open above it. Before, it went on
  recording and speaking behind that page.
- The voice download gives up on a silent connection after 30 seconds and can be
  tried again.

### Productions, cast and accounts
- Invites survive signing in, signing up and confirming the email.
- An invite link opens once and leaves open work alone: joining asks before it
  closes a rehearsal, an import or the editor. On iPhone, a link that starts the
  app is no longer lost.
- When the server ends a session, for example after a password reset, the app
  says so and asks you to sign in. A rehearsal, recording or edit that is open
  stays open until you leave it, and nothing on the device is lost.
- People who joined without a part are listed and can be given one.
- Setting up the whole cast twice no longer creates people twice.
- A script shared with you is read only. Only the director can change it.
- A line being edited is kept when its panel closes, and the panel stays open
  while the line cannot be saved.
- One person can play several parts. A production made while signed out can be
  shared with a cast.
- Password reset, account deletion, confirmation before signing out or removing
  someone who has joined.
- Directors whose production was made with the old web editor can read their
  script again. They may now see productions in the app that were missing from
  their list until now.
- A production that is already gone from the server can be removed from the
  device.
- Deleting a production is fast, also with thousands of recordings.
- The server checks more strictly what an app or web page may write, and two
  productions that are saved at the same moment cannot affect each other.
- Deleting your account removes your own recordings too. Files the app cannot
  remove right away stay on a list on the server.
- Renaming or merging a character moves every actor with it, also those this
  device has not seen yet and when you leave the screen at once.
- Picking a contact keeps the phone number or email already typed.
- One line editor on phone and tablet, with Undo for deleting, splitting,
  merging and renaming. Import can be cancelled and is not discarded by
  accident.

### Web editor
- Saving, creating, inviting and joining work again, on a phone and with the
  keyboard too. Unsaved text is kept when switching productions.
- Finished lines are saved while you type the next one, and the page recognises
  its own save when the answer was lost.
- "Edit line" always changes the line it was opened for.
- Split keeps every word of the line. Merge joins only lines of the same
  character that you can see, and keeps the direction of the second one.
- Edits given up with "Load from Cloud" are no longer saved afterwards.
- The import finds far more names and keeps whole speeches, much like the app.
  It says so when it had to leave out a large part of a file.
- On a phone, the last buttons of a page are no longer behind the toolbar.
- Renaming or merging a character also changes the part in the cast.
- Importing a script again keeps scene names and notes, also with new acts, and
  a long, very different script no longer freezes the page.
- A sign-in link for another account asks before it changes who is signed in.
- The page loads one fixed version of its outside script and refuses any other.

### Project
- `scripts/check.sh` also passes on a Mac. Three app tests are skipped there and
  run in CI on Linux.
- The Supabase commands in `docs/RELEASING.md` name the live project
  (`--remote`); version 3 of the tool uses a local database otherwise.
- CI compiles iOS and Android and runs the Flutter, Python, database and web
  editor tests. The native iOS and macOS tests and the tests that need a device
  still have to be run by hand.
- Both ship scripts, and the fastlane lanes that call them, run the same tests
  first. They insist on Flutter 3.44.9, as CI does, and upload exactly the
  Android bundle that was verified. They also notice files that change, or
  another branch, while the tests run.
- The first iPhone build no longer leaves a changed file behind that stopped the
  next release step. Play release notes no longer stop the Android release, and
  neither does the icon check after an update of the project folder.
- `docs/RELEASING.md` now covers the server steps from the start, with a backup
  before the migration, which cannot be undone.
- The licensed script PDF is no longer in the tree. It is still in history.
- The privacy policy, support page and store texts say what is really processed
  on the device, what the cast can see, and what the phone's own speech services
  may receive.

### Not verified
- The merged rehearsal and quiet-speaker code has been installed on a phone but
  not tried in a rehearsal.
- Account deletion has not been run against the real storage service, and the
  web editor has not been tried since it was deployed.
- Password reset emails open the reset form only once its address is allowed in
  the Supabase dashboard (`docs/RELEASING.md`, step 4).
- CI has not run on this build's commit. The same checks passed on the Mac.
- Android has not been built or shipped from it.

## 0.1.1+171 — 2026-10-11 (TestFlight)

Found from a field session on build 170 (log and takes pulled from the phone;
the take replayed through Apple's recognizer on a Mac):
- **A long speech said in full ended at a 5% match and waited out the
  timeout.** Apple's recognizer can start its text over inside a session,
  with no final result and no error: after "believe none of us" its next
  partial held one word. The line was scored against whatever the recognizer
  currently showed. The transcript is now kept in segments (`LineTranscript`)
  and a fresh start no longer discards what was heard; a revision or a
  retracted guess is still honoured. Tests drive the real channel path with
  the words of the take. Not yet run on a device.
- **"Ha, ha! Are you honest?" timed out at 60% on every attempt.** The
  recognizer does not write laughter down: replayed, the take comes back as
  "Are you honest", 3 of the line's 5 words. Laughter and hesitation sounds
  ("ha", "hm", "um"…) are no longer words a line is scored on. (An earlier
  guess, that it wrote "haha" as one word, was wrong; joining and splitting
  words to the script's own stays, for "can not"/"cannot".)
- The nunnery fix is also tested against the recognizer's own 140 results
  for the take (`test/fixtures/nunnery_recognizer_results.json`). They
  showed a second thing: the recognizer rewriting its opening words while
  losing one ("Go thou ways" → "Goth ways"), which is a revision and is now
  treated as one.
- The log now records, as counts only, when the recognizer ends a session or
  starts its text over mid-line, and how many results and words each line
  got (to tell a recognizer that went quiet from a line that was misheard:
  the open "Are you fair?" question).

Recording:
- **"Couldn't record your line — check microphone access" one line after
  Restart Scene.** Restart Scene, Back and Pause left the line without
  ending its recording, and the recorder refuses to start while one is
  active (also in the build 170 log). The recording now ends with whatever
  leaves the line, in one place (`LineCapture`); a start that is refused
  clears a leftover recording and tries once more; and a line left while the
  recorder is starting no longer leaves a recording running. Not yet run on
  a device.

Generated voice:
- **A semicolon got a pause of a second or more.** A line is spoken as
  several clips, a semicolon was treated as a place to cut, and every clip
  has ~0.3 s of quiet before the voice and ~0.7 s after. A semicolon no
  longer cuts a line, and where a line does have to be cut the quiet at the
  join is trimmed to the pause the voice itself makes there (~0.4 s at a
  comma or semicolon, ~0.65 s at a full stop). Measured on two clips
  generated on the phone: 1.05 s at the join before, 0.38 s after. Not yet
  heard on a device.

Demo script (audited word for word against Gutenberg #1524, compared with
Folger and MIT: no wrong, missing or misattributed words):
- Ophelia's "longed long to re-deliver" was spoken "ray deliver": the
  pronunciation dictionary has "re" only as the musical note. The demo now
  uses Folger's spelling, "redeliver".
- Gutenberg's direction markup no longer shows: `[_Exit._]` is `[Exit.]`, and
  directions inside a speech (`[_To Ophelia._]`, `[_Aside._]`) are
  parenthesised, which the importer treats as directions.
- `BARNARDO` cue was missing its full stop.
- These are made by `scripts/make-demo-script.py`; a test fails if the
  bundled file is not what the script generates.
- Someone who already loaded the demo keeps the old text until they load it
  again.

## 0.1.1+170 — 2026-10-10 (TestFlight)

Found from a field session on build 169 (log, recorded takes and generated
voice clips pulled from the phone):
- **Cut off mid-speech.** The mic level was compared with a fixed value; a
  quiet speaker talks at that level, so 2.5 s after a long line passed the
  match threshold the app decided they had stopped (the take ends mid-word).
  "Quiet" is now judged against the speaker's own level once the recognizer
  has heard them (`SpeakerLevel`); a normally loud speaker is unaffected.
  Test built from the real take's levels. Not yet run on a device.
- **Share did nothing.** iOS refuses the share sheet without an anchor
  rectangle; Debug Log → Share, the two "Edit on the Web" shares and two
  export fallbacks passed none (or an empty one). All share calls now pass
  one, and a test fails if a new call doesn't.
- **Debug Log → Send to developer** printed a raw database error when not
  signed in. It now sends as guest feedback (needs the guest-feedback
  migration) and, when refused, says to use Share.

Committed after build 170 was cut (not in it):
- The unapplied account-deletion migration no longer takes a table lock on
  storage (it could be held in a loop to stall all uploads). A recording
  uploaded in the instant an account is deleted is instead picked up by
  `complete_account_deletion()`, which the app now always calls once.

## 0.1.1+169 — 2026-10-10 (TestFlight)

**Server side:** `20261010120000_guest_feedback.sql` was applied to
production on 2026-10-10, after this build shipped.
`20261010130000_account_deletion.sql` was NOT applied until 2026-12-26; before
that, Delete
Account answers "The server couldn't delete your account. Nothing was
deleted."

### Beta feedback
- New **Send feedback** screen: what happened, an optional reply address,
  and an optional diagnostic log, sent to the developer with the app and OS
  version. Reachable from the home screen, Settings, a production's menu,
  the About dialog, and the sign-in screen.
- A report that can't be sent says so, keeps the text, and offers email
  instead. Each report carries its own id, so retrying after a dropped
  connection cannot store it twice; leaving the screen is held while a send
  is in flight.
- Guests can send feedback once the `guest_feedback` migration is applied
  (30 an hour / 200 a day across all guests, 120 kB each, insert-only).
- The attached diagnostic log no longer carries recording URLs (which held
  the character name), file names with apostrophes or commas, quoted titles
  and character names, or script text from JSON errors.

### Account deletion
- **Settings → Account → Delete Account.** Names every production that goes
  with the account, including ones that exist only on this device, and
  takes a typed confirmation. The server deletes the account and its
  productions in one transaction, then the app removes the audio files and
  this device's copies. See `docs/RELEASING.md` § Account deletion.
- Fixed: after signing out and continuing as a guest, new productions were
  saved under the signed-out account and vanished at the next launch.
- Deleting a production now also removes its saved settings, imported PDF
  and voice cache from the device.

### Invitations and first run
- Every invitation now says where to get the app (the TestFlight link) and
  gives the join code before the `castcircle://` link, which many mail and
  chat apps don't make tappable.
- Sign-in: a failed sign-in points first-time users at "Create an account"
  and anyone who forgot their password at "Trouble signing in?"; signing up
  with an address that already has an account says so instead of showing
  "Confirm your email" for a message that is never sent.
- The About dialog shows the real version and build (it said 0.1.0).
- Analytics events no longer include the character name.

### Validation
- Three independent adversarial reviews (SQL/RLS, the deletion flow, and
  feedback/invitations/public pages) ran against the first draft and
  rejected its account-deletion design (it removed audio before deleting
  the account) and its guest rate cap (one multi-row request bypassed it).
  Both were rewritten, and a fourth review of the rewrite found no blocker
  in the migrations and one client defect, also fixed (the app could clear
  local data without the server's word that the account was gone). Both
  migrations were re-run against a local Postgres 14 built from every
  migration in the repo, including the reviewers' attack cases. 837 tests
  pass.
- Not verified: nothing here has run on a device, and account deletion's
  Storage API half has never run against the real service.

## 0.1.1+167 — 2026-09-07

### Adversarial review follow-up
- Fix startup database contention: UI and sync queue share one connection;
  install the lock timeout before enabling WAL. Preserve existing productions.
- Keep unclaimed legacy account productions out of the signed-out guest
  list; schema 12 lets the matching organizer or cast member claim them on
  sign-in. Preserve existing account assignments and production data.
- A spoken `End of Play` no longer removes intervening scenes simply because
  an author biography occurs later. Only the final unambiguous ending is
  eligible, and the check avoids repeated scans of large document tails.
- Match colon-prefixed speaker cues and exact short dialogue bodies when
  locating source text, while retaining rejection of weak short-text matches.
- Validation: 701 tests passed, one existing test skipped, including the
  real Wrinkle PDF, failure/retry migration fixtures for versions 9–11, and
  actual SQLite startup contention and concurrent production/sync writes.

## 0.1.1+166 — 2026-09-07

### Keep publisher text out of dialogue
- Strip complete Stage Partners copyright/website and license footer lines,
  including PDFKit's combined footer columns. Preserve page-number evidence
  until running-title detection finishes, then discard the numbers as noise.
- Exclude author biographies following an explicit end-of-play marker.
- The real Wrinkle PDF regression now checks Calvin's exact clean line and
  source page 14, plus absence of publisher footers and running titles across
  the imported script. Already imported scripts need to be imported again.

## 0.1.1+165 — 2026-09-07

### Restore production creation after switching beta branches
- Database schema 11 repairs the missing `productions.account_namespace`
  column and index on databases from the review branch (schema 10), including
  those subsequently opened by main or the merged build. Existing production
  rows are retained; guest and signed-in creation are covered by upgrade tests.

### Import A Wrinkle in Time without unnecessary OCR
- Combined headings such as `Act I Scene 2` now retain a shared act identity
  and a separate scene. Previously all 13 scenes counted as separate acts,
  causing the PDF quality check to reject valid embedded text and fall back
  to OCR. Apple PDFKit extraction of the local 55-page script now passes the
  full import pipeline with 2 acts, 13 scenes, and 1,140 dialogue lines.
- Validation: 687 tests passed, one existing test skipped; no analyzer errors
  or warnings. The licensed PDF and its extracted text are not committed.

## 0.1.1+155 — 2026-08-14

### A gender you set now stays set
- Character gender is re-derived from the name every time a production is
  opened rather than stored on the saved lines — and the load path the home
  screen uses (`buildParsedScriptWithCloudScenes`, also used by join and the
  production hub) rebuilt characters from inference alone, ignoring the
  choices saved from the character manager. Setting a character's gender by
  hand therefore reverted the next time you opened the production. Explicit
  choices now win on every path out of that function, including its early
  returns, and they stay scoped to their own production.

---

## 0.1.1+154 — 2026-08-14

### Voices
- **The King is no longer a woman.** Character gender drives voice
  assignment, and gender inference only matched titles as PREFIXES ("KING
  CLAUDIUS"), so a character called plain "KING" fell through to the female
  default — as did POLONIUS, BARNARDO, MARCELLUS, FRANCISCO, ROSENCRANTZ and
  GUILDENSTERN, which weren't in the name lists. Nine of the demo's eleven
  parts were female. Whole-name role words are now understood (KING, QUEEN,
  NURSE, FATHER, FIRST SOLDIER, THE KING, OLD MAN…) and the classical
  Shakespeare parts are in the lists. The demo's cast is asserted
  name-by-name in a test.

### Rehearsal audio
- **The first line no longer loses its opening syllable** (Android). The
  audio output is asleep when rehearsal starts — focus is requested and the
  route opened microseconds before the first samples — and the hardware eats
  the start; every later line is fine because the output is awake by then.
  The first line after an idle gap is now played with a short run of silence
  in front, so what gets eaten is silence. Only on a cold start: mid-rehearsal
  this would just add a pause before every line.

---

## 0.1.1+153 — 2026-08-14

### Icon
- **The masks are the subject now.** At launcher sizes the icon read as a
  twisting swirl — the comedy/tragedy masks sit in the middle of a
  composition whose outer two thirds are swirl, and they vanished below
  ~80px. Every icon is now rendered from the centre 52% of the artwork, which
  makes the faces legible at 60px. `scripts/generate-icons.py --crop` tunes
  it. The Android adaptive background still blurs the FULL frame — blurring
  the crop ringed the icon in grey, because the crop's own edges are the
  bright white swirls.

### Speech
- **"Long live the King" said /laɪv/, not /lɪv/** (Android). espeak-ng reads
  the subjunctive as the adjective. Verified with `espeak-ng --ipa`: it's
  wrong for "Long live", "Let him live", "May he live" and the
  sentence-initial imperative ("Live and let live"), and already RIGHT for
  "I live in Denmark", "to live", "we must live" and every adjective use.
  Only the measured-wrong contexts are rewritten, to a respelling espeak
  reads correctly.
  - Android only, deliberately: iOS uses Misaki, which tags parts of speech
    with NLTagger and already says this correctly — and the respelling is in
    none of Misaki's dictionaries, so applying it there would push a
    known-good word into its fallback network.
  - Applied before the synthesis cache key, so a line already cached with the
    wrong pronunciation is re-synthesised rather than replayed.

---

## 0.1.1+152 — 2026-08-14

### Live Line Matching could never install (Android)
- **Fixed: the download wrote compressed bytes to disk.** `tokens.txt` failed
  verification on every single attempt — "size 3324 B != expected 6310 B" —
  so Live Line Matching could not be installed at all. The CDN gzips
  `text/plain` whether or not the client asks for it, and the downloader runs
  with `autoUncompress = false` (so the bytes on the wire are the bytes on
  disk), which meant 3324 gzipped bytes were saved under a name the verifier
  expected to be the 6310-byte file. Only that one file was affected: the
  three `.onnx` files are binaries a CDN won't compress.
  The downloader now asks for `identity` — which also restores a real
  Content-Length for the progress bar — and decodes anyway if a server
  compresses regardless. Verified against the real URL: 6310 bytes, matching
  sha256, in both cases.
- The archive downloader got the same header for the same reason.
- **The tile no longer implies it's coping.** With four files behind one row,
  one could fail while the rest carried on, showing a spinner next to a red
  error and nothing to say the group could no longer succeed. It now reports
  "N of 4 files installed · 1 failed", and while others are still in flight
  the error says to tap download again when they finish.

---

## 0.1.1+151 — 2026-08-14

### New-user flow
- **A walkthrough on first launch.** Four pages: what the app does, how a
  script gets in, the three ways to run a scene (Listen / Read / Cue), and
  how to get a cast into it — including the specifics, since "you can invite
  people" without saying how is decoration: share the production's join code,
  or Cast & Roles → tap a character → Invite to send one actor a link
  straight to their part. It ends on the two things a new user can actually
  do next rather than on "Done", and it's reachable any time from ⓘ → How it
  works.
- **A bundled demo production.** Two scenes of Hamlet — the sentries on the
  platform, and the "To be, or not to be" scene through the Ophelia
  exchange — cast in British RP voices (`shakespearean` preset, `en-GB`),
  opening with HAMLET already selected so the first screen is a rehearsal
  rather than a dropdown. Importing a PDF was the single biggest thing
  between installing the app and understanding it.
  - Labelled as a demo in the title and on its card ("Demo — sample script,
    stays on this device"), and it is exactly that: no organizer, no join
    code, nothing written to Supabase. A demo that created cloud rows would
    put a fake production in every tester's account and hand out an invite
    code to a play nobody is staging.
  - Loading it twice reopens the same production instead of stacking
    duplicates, and it won't overwrite a part you picked yourself.
- The first-launch steps are now sequenced — walkthrough, then the
  AI-voices download offer. Fired together, the download sheet landed on top
  of page one.

---

## 0.1.1+150 — 2026-08-14

### Rehearsal
- **Fixed a mangled rehearsal header.** On a phone the controls (A−/A+,
  Fast, Read/Cue, Playing, progress) take nearly the whole row, leaving the
  scene title ~60dp — and with no line limit it wrapped one word-fragment
  per line ("ACT / I, Sc / ene / 1"), inflating the header to a third of the
  screen. The title now ellipsises on one line, and the location subtitle
  only shows where there's room for it (≥600dp). Found in a Play screenshot
  capture on the Galaxy, not by looking at the code.
- **"Tap your AirPods" no longer appears on Android**, where there are none;
  the hint names the headset button instead.

### Release tooling
- Play screenshots: the pipeline no longer throws away a whole capture run
  when the test reports a debug-only framework assertion after every frame
  has already landed — it converts what it captured and says loudly that the
  run failed. `--convert-only` re-runs just the conversion.
- The Play set is now an explicit, ordered 8 (Play's maximum), rehearsal
  first; anything captured but unused is named in the output. Preflight
  rejects more than 8 screenshots.
- The screenshot test no longer writes to the device it runs on: it used the
  real on-disk database (seeding a Hamlet production into whatever phone was
  attached) and left `auth_skipped` / `screenshot_mode` flipped. It now uses
  an in-memory database and restores both preferences.

---

## 0.1.1+149 — 2026-08-14

### App icon
- **New CastCircle artwork everywhere.** Every platform was still shipping
  the placeholder Flutter logo — including the Google Play listing icon and
  feature graphic. All of them now render from `assets/castcircleicon.jpeg`
  via `scripts/generate-icons.py`: iOS (15 sizes, opaque), macOS (Apple's
  rounded-rect grid), Android (legacy, round, and adaptive foreground /
  background layers), and the Play store graphics.
- **Dark launch screen.** The app is dark-only, but the launch window was
  white on iOS and on light-mode Android, so every cold start flashed white
  before the first frame. Both now launch on #121212 with the icon.

---

## 0.1.1+148 — 2026-08-14

First Android-ready build. Two months of iOS-only iteration folded in, plus
the OCR cleanup workflow rebuilt around seeing the original scanned page.

### Fixing a scanned script
- **See where a line came from.** Opening a flagged line's source page
  re-reads that page and highlights the exact region the text was taken
  from, scrolling it into view — so a garbled line is obvious at a glance
  instead of a hunt down the page.
- **Walk the whole queue in one place.** The page view steps through
  flagged lines (Prev / Next) with the text editable in place, plus
  "Looks right" to confirm a line and "Remove" to drop one you can see was
  crossed out. Same walk-through in the script editor for cleanup after an
  import is accepted.
- **Pages are right.** A mapping bug pinned most lines to the wrong page;
  98% now resolve to the page their text is actually on (measured against
  the full scan), up from 46%.

### Rehearsal
- **Background noise no longer stalls a line.** A completed line confirms
  on the evidence that it finished, instead of waiting for a silence that a
  noisy room never delivers.
- A line that can't be matched at all now advances with an explanation
  rather than sitting there.

### Import
- The screen stays awake through OCR: an 82-page script no longer takes
  three times longer because the phone froze the app mid-import.
- Android reads scanned PDFs with the same engine as iOS.

### Under the hood
- A 174-finding review pass across the app: background downloads survive
  the app being killed, database migrations can't silently mask a failure,
  the recording file can't be truncated by a race, and the join flow now
  requires the production's join code.

## 0.1.1+86 — 2026-06-15

Responsive polish for phones and tablets, plus two fixes targeting the top
complaints in competitor reviews (uneven recording loudness, lost rehearsal
progress).

### Tablets & phones
- **OCR review is now a two-pane master/detail on tablets** (≥720dp with a source
  PDF): the editable line list on the left, the selected line's scanned source
  page pinned on the right and following selection. Phones keep the single-column
  list with a modal page viewer.
- **`PdfPageView` reacts to selection changes** (`didUpdateWidget`): a full
  re-render when the page changes, a cheap zoom re-target when only the line moves
  within a page.
- **14 list/form screens now cap their content width on tablets** via the existing
  `ContentConstraint` helper (settings, cast manager, recordings browser, rehearsal
  history, join, auth, script import, character/scene editors, AI-models &
  model-download, voice config, etc.) so content no longer stretches edge-to-edge
  on an iPad. Phone layouts are unchanged. The recording studio stays full-bleed by
  design.
- **The rehearsal reading column is capped at 760dp on tablets** so script lines
  stay comfortably readable instead of spanning the full width.

### Rehearsal
- **Progress autosave + resume.** The current line position is checkpointed per
  production + scene + character + mode and restored on re-entry ("Resumed where you
  left off (line N) · Start over"). Saved debounced on advance, immediately on app
  background (`WidgetsBindingObserver`), and on dispose. A force-quit no longer drops
  you back to line 0. Checkpoints expire after 14 days and clear on scene-complete or
  restart.
- **Recording playback loudness normalization.** A new native `AudioAnalysisPlugin`
  measures each recording's RMS/peak from the file itself, so it works for recordings
  made locally *and* ones received from castmates over the cloud. A per-file volume is
  applied at every playback site (rehearsal primary + understudy, studio preview,
  recordings browser). just_audio on iOS can only attenuate, so this normalizes
  downward toward −18 dBFS with a 0.3 floor — collapsing a ~25 dB cross-recording
  spread to ~3.6 dB for the common case (verified on macOS against AAC tones). Gains
  are cached per path and prefetched so normalization adds no playback latency.

### Fixes
- **Data loss:** `saveScriptLines` now wraps its delete-then-insert in a single
  transaction, so a crash mid-save can no longer wipe a production's script lines
  with nothing restored.

---

## 0.1.1+85 — 2026-06-14

- **Low-OCR review list.** Imported lines are scored against a 2,936-word theatrical
  lexicon (plus rec-confidence from PaddleOCR) and bucketed into "review & edit" vs
  "likely not script" (margin notes / handwriting). An editable review screen lets
  the user correct misreads inline or bulk-remove non-dialogue; a sharper merged
  signal (tokenizer + diacritic handling) cut false positives.
- **PDF page viewer in the review flow** — a "View page" button opens the original
  scanned page (extracted into a reusable `PdfPageView`), and the script editor now
  rebuilds a stable `Documents/scripts/{id}.pdf` path so the source page survives an
  app reinstall.

## 0.1.1+84 — 2026-06-14
- PaddleOCR DBNet unclip 0.6 → **0.4**, recovering merged tight-leaded lines on
  dense scans (e.g. one page dropped from 13 low-OCR lines to 2).

## 0.1.1+83 — 2026-06-14
- **Stop speaking — and stop expecting — stage directions.** Parenthetical/bracketed
  directions (including OCR-dropped unclosed ones running to end of line) are stripped
  from both TTS playback and STT matching, so the app no longer reads "(MRS. GARDINER
  turns to the audience…)" aloud or penalizes the actor for not saying it.

## 0.1.1+82 — 2026-06-14
- **Faster cue-to-line response:** the rehearsal loop fast-advances after a brief
  silence once the actor has covered ≥90% of the line's words, instead of waiting out
  the full confirm window.

## 0.1.1+81 — 2026-06-14
- **Reduced rehearsal latency** between the actor's line and the next spoken line:
  the next other-character line's Kokoro TTS is prefetched in the background while the
  actor speaks, with a tunable "pause before next line" setting.
- Added a competitive-analysis doc (loved / pain-point review themes per competitor,
  and App-Store review-region notes).

## 0.1.1+80 — 2026-06-14
- **Removed the on-device Gemma LLM** ("script AI cleanup") entirely — ~3,500 lines —
  in favor of the PaddleOCR + heuristic-parser pipeline.
- PaddleOCR settled on a **static unclip (0.6) + per-page automatic render scale**
  (`min(6.0, max(1.0, 1800/longSidePt))`); no per-document auto-tuner needed.
- Committed a public-domain OCR test corpus (six pre-1929 scanned scripts, image-only),
  plus license-analysis and OCR-test-set-sources docs; added a `parse_stats` tool that
  runs the real `ScriptParser` on OCR text and scores the character roster against an
  answer key.

## 0.1.1+77–78 — 2026-06-14
- **Fixed the real "totally broken OCR output" bug:** `renderPage` was double-flipping
  the page (rendering it upside-down/mirrored). Found by building the actual Swift
  pipeline on the Mac rather than round-tripping to the phone.
- Tuned DBNet unclip for copier scans (1.3 → 0.8) to fix garbled character names; fixed
  on-device PaddleOCR box clipping; added a per-page OCR progress indicator for PDF
  import.

## 0.1.1+74–75 — 2026-06-14
- **Added on-device PaddleOCR (PP-OCRv6 small, fp32) via ONNX Runtime** as the import
  OCR engine (`PaddleOcrPlugin.swift`: PDFKit render → DBNet detection → CTC recognition),
  with ML Kit as fallback.
- Fixed an AI-cleanup relaunch loop (cancel/failure now clears the checkpoint; silent
  auto-resume replaced with a Resume/Discard prompt).

---

## On-device Gemma era — 2026-06-12 → 2026-06-13 (builds 69–72)

A since-removed experiment running Gemma 4 QAT on-device for script structuring.
Retained here as history:

- Ran Gemma 4 QAT on-device via llama.cpp / mlx-swift-lm with batched parallel and
  continuous-batching decode; act/scene-label normalization carried across chunks.
- Hardened generation: `<end_of_turn>` stop token, 800-token cap, live token streaming,
  load/generate phase surfacing, 120s timeout, runaway-gen cap, GPU-wedge abort+resume.
- Added a Script AI Debug screen; moved Supabase off the create/open-production UI path
  to fix latency; `ship-testflight.sh` one-command TestFlight ship via the ASC API key.
- Fixed multi-user recording sync (upsert conflict, stale takes, realtime channel leak);
  upgraded to Riverpod 3 / go_router 16; ported STT controller behavior.

---

## 0.1.1 release line — 2026-03-25 → 2026-04-05 (builds 57–58, Android parity)

- Add screenshot pipeline and README image grid.
- Android feature parity, system TTS fixes, and Fastlane setup.
- Fix cloud sync and deletion regressions; `stable-pre-codex` checkpoint.
- Release 0.1.1 (build 58); build 57 with dSYMs uploaded.

---

## Web editor, recording sync & hardening — 2026-03-18 → 2026-03-20 (builds 35–58)

- **Web editor:** full rewrite (top nav, full-page recordings, modern UI), "Edit on
  Web" deep-linking to a production, share-link fixes, recordings tab with playback.
- **Recordings:** multi-user sync for cast rehearsal (moved to production load,
  multi-device), delete/re-record in the browser, re-upload fix, preserve line UUIDs
  on cloud save, resolve stale paths after reinstall.
- **Audio capture:** fixed format/duration issues (PCM → M4A, native AAC, silence
  trimming), added "Send to Developer" with debug logging.
- **Crashes & stability:** fixed Kokoro TTS TestFlight crashes, MLX GPU / G2P NLTagger
  crashes, STT `installTapOnBus` NSException, rapid AirPods-tap stack overflow and null
  crashes, background TTS crash.
- **Rehearsal:** AirPods / Action-Button jump-back (to cue lines, not just the actor's
  line), wakelock during rehearsal, fast-mode toggle live during playback, readthrough
  mode.
- **Import/parser:** native PDFKit text extraction fallback, Folger Shakespeare export
  support, multi-character lines ("MARY, KITTY, LYDIA"), dictionary-based OCR confidence,
  PDF page viewer in the editor, markdown parser.
- **Data safety:** three-layer script backup, safe DB migrations (catch errors to avoid
  data loss).
- **Cloud/join:** Supabase RLS + SECURITY DEFINER RPCs for the join flow, auto-push
  scripts to cloud on save, fixed auth redirect loop, share-sheet fix.
- **Android:** platform support, Firebase, sherpa-onnx Kokoro TTS + model download UI,
  release signing; tablet/iPad responsive layouts.
- Firebase Analytics / Crashlytics / Performance; App Store submission assets (privacy
  policy, support & landing pages, Info.plist privacy keys); Fastlane for TestFlight.

---

## On-device ML foundation & first rehearsal app — 2026-03-13 → 2026-03-18 (builds 1–35)

The initial build-out, from project design to a working rehearsal app.

- **TTS:** Kokoro on-device via MLX (`kokoro-swift`), vendored MisakiSwift to fix a
  launch crash; per-production voice presets + per-character overrides; per-character
  gender assignment; voice graph coloring.
- **STT:** MLX Parakeet (replacing Whisper), vocabulary-aware correction, streaming
  transcription, per-actor STT adaptation, continuous listening for seamless delivery.
- **Voice cloning research:** KokoClone MLX port, Qwen3-TTS benchmarks, ZipVoice;
  later removed from the app UI (service kept as documentation), understudy fallback.
- **Rehearsal flow:** always-scroll-to-current-line, don't cut off long lines, faster
  transitions, character selection starting at the first line.
- **Cast & roles:** join codes, invitations, rehearsal-first UX; production-level
  script dialect with per-character override.
- **Import/parser:** Shakespeare/Gutenberg formats, stage-direction detection, OCR
  parser fixes, comprehensive parser test suite, sample scripts.
- **Backend & infra:** Supabase schema + credentials wired into startup, web editor,
  cloud sync, production hub; persistent device login; raised iOS deployment target to
  16.0; model download scripts + one-command setup.
- Initial project design (README + implementation plan), renamed LineGuide → CastCircle.
