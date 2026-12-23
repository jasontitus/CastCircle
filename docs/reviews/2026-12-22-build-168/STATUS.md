# What was done about each finding

78 findings: 72 fixed in code, 1 partly (F17), 5 left on purpose (F9 to F13).
"Needs the migration" means the app falls back to the old behaviour until
`20261222120000_script_sync_and_accounts.sql` is applied.

Nothing here has run on a phone or against the live server yet. The device
checks are at the end.

**Next:** work through the [update checklist](UPDATE.md).

## Second review

Three independent reviews of the fixes found 29 more defects, 28 of which are
fixed, most of them with a test. Changes in the iPhone and Android recorder code
were only read and compiled, not run. The other defect is a wording decision for
the owner: the privacy policy does not mention Firebase Analytics, Crashlytics
or Performance.

The main ones fixed:

- Web editor: typed text was lost when clicking another row's button; importing
  a script again detached its recordings; a reset link took over other tabs.
- Removing more than 50 recorded lines could never be confirmed.
- Deleted takes could stay with the cast after a lost reply or a late upload.
- Each take now belongs to the account that recorded it, so people sharing a
  device do not upload each other's takes.
- Edits made after the session expired were lost.
- Play tapped while voices reload could leave the scene stuck.
- Android asked for the microphone in a loop, and dropped quiet takes.
- Cast members who left could not be removed. Invited people who already had an
  account were told to wait for an email.
- The invite is now also kept when the app is closed.

A last check of the data fixes found no take that is lost when updating from
build 168, and two rare defects, now fixed: "Keep old" while the new take was
still uploading left the cast with the new take, and on a shared device takes in
a very old joined production could go to the next account that signed in.

## Adversarial review

A third review tried to break the result: the server, the data on the phone,
rehearsal, the screens, the web editor, and the tests and release steps. It found
69 problems, some of them older than this work. It also broke the code on purpose
in 87 places to see whether a test would notice; 31 of those went unnoticed.

Everything found was fixed, and people who had not written the fixes then
reviewed them, area by area, until no serious defect was left. Several first
fixes only worked in the case that had been tested, and were corrected.

The fixes are listed in the [changelog](../../../CHANGELOG.md). Known and left:

- iPhone: if iOS closes the app's window in the background and builds it again,
  an old invite may be shown once more.
- A phone whose clock is wrong: a re-recorded take can be refused, with a message,
  when it is sent more than two minutes after it was recorded.
- A take that is deleted before it was sent leaves an older take of the same
  line, if there is one, with the cast. Build 168 does the same.
- Android phones with only network voices for a language: the phone's speech
  service reads the lines when the app's own voices are not loaded.
- App: undoing a merge gives back only one part to a person who played both.
  Give them the other part again. The web editor says so; the app does not yet.
- App: renaming a character moves only the cast the phone already knows. After a
  rename on the web, open Cast & Roles first, or give the part again.
- A recorded line that is cut and brought back has to be recorded again for the
  cast, and a take still waiting for a cut line keeps trying to upload.
- An app that is open while the migration runs uses the slower way of saving
  until it is restarted.
- Web editor: importing a text with cues like "MR. BENNET." can give the name
  without its title, so Mr. and Mrs. Bennet share one. `preProcessText` splits
  the line after "MR."; simply not splitting there made a second import of our
  own export worse for two samples, so it needs a careful fix.

## Reliability

| Finding | Result |
|---|---|
| R1 | Paged reads checked against the server total; incomplete scripts are refused |
| R2 | One file per capture; open captures are discarded in Dart and Swift |
| R3 | App-lifetime saver; edits are captured at once and flushed on pause, switch and sign-out |
| R4 | Durable outbox, sent on start, reconnect and sign-in, with backoff |
| R5 | Dialog lists the recorded lines and who recorded them; ids kept on re-import. Removing them together with their recordings needs the migration |
| R6 | Providers follow the account |
| R7 | Web editor rebuilt on the server functions. Needs deploying |
| R8 | One cast row per part. Needs the migration to store a second part |
| R9 | "Share with a cast" for productions made while signed out |
| R10 | Paths resolved on load; missing files are reported |
| R11 | Save dialog with counts; replacing is opt-in |
| R12 | Every take gets its own file; the old one goes only after the new one is saved |
| R13 | The line is fixed when recording starts |
| R14 | Saves carry the version they are based on. Fully protected only with the migration |
| R15 | An older take never replaces a newer one. Needs the migration |
| R16 | A skipped recording no longer plays late |
| R17 | Score resets before the first wait |
| R18 | Uploads belong to an account and keep retrying |
| R19 | Durable cloud delete; cached takes are pruned only after a complete fetch |
| R20 | Storage names no longer contain the character name |
| R21 | Every line belongs to one scene |
| R22 | Joining clears the previous script; "none yet" and "could not load" differ |
| R23 | Invitations are queued durably; an accepted one is recognised |
| R24 | Voices unload and reload on demand |
| R25 | CI, pinned Flutter, release gate, repaired Python tools and Linux lock test |
| R26 | Headset buttons do nothing on the summary, except jump back |
| R27 | Android pauses for calls and unplugged headphones |
| R28 | Late start-up failures complete; the Android voice isolate restarts |
| R29 | Character counts include shared lines; lines, scenes and outbox are saved together |

## Usability

| Finding | Result |
|---|---|
| U1 | "Can't hear you" strip with Settings and Next line |
| U2 | Text scrolls, controls stay |
| U3 | Leaving saves first, and asks when saving fails |
| U4 | Invite kept until the server answers, for up to 14 days, also when the app is closed |
| U5 | In the app and on the web page. Needs the redirect URL |
| U6 | Settings > Delete account. Needs the migration; until then it gives the support address |
| U7 | "Line?" and "If I go quiet" |
| U8 | Undo for Restart; leaving offers to save |
| U9 | One helper closes the menu only when it is open |
| U10 | One line editor for phone and tablet |
| U11 | Named controls, 48-point targets, live region. VoiceOver and TalkBack not tried on a device |
| U12 | Tested from 320x568 and at double text size |
| U13 | Import and home scroll in landscape |
| U14 | Lines nobody listened to are not scored |
| U15 | Undo; directions and headings can be edited |
| U16 | Confirmation, and Undo for pending invites |
| U17 | Stops and saves before moving on |
| U18 | New invite text and email keyboard |
| U19 | A role, or "Join without a character", is required |
| U20 | Same as R11 |
| U21 | Menu and larger targets on phones |
| U22 | Everything reachable by keyboard |
| U23 | "Check your email" with resend |
| U24 | Keep or Discard; Cancel while reading |
| U25 | Row menu, "Not shared yet", Retry uploads |
| U26 | Listen, Read and Cue everywhere |
| U27 | Tip shown on iPhone only |
| U28 | Dead control removed, Advanced section |
| U29 | Plain messages; details go to the log |
| U30 | "Later" is remembered |
| U31 | Highlight follows the selected line |

## Performance

| Finding | Result |
|---|---|
| F1 | Prepared audio is owned and released properly |
| F2 | RMS levels with session ids |
| F3 | Prepares during recordings |
| F4 | Checked with 4,000 recorded lines; locks one production only. Needs the migration |
| F5 | Loaded on first use, released after 60 s idle. Saving not measured |
| F6 | Released under memory pressure |
| F7 | Sends changed lines only. Needs the migration |
| F8 | Page results cached and shared |
| F9 | **Not done.** Suspected only; needs a device trace first |
| F10 | **Not done.** Padding protects word endings; judge on a device |
| F11 | **Not done.** Same reason |
| F12 | **Not done.** Suspected only; needs a device trace first |
| F13 | **Not done.** Threading change to judge on a device |
| F14 | Manifest saved during a sync |
| F15 | One round trip per take. Needs the migration |
| F16 | Selecting a line no longer redraws the script |
| F17 | Partly: 2.4 MB of artwork no longer ships; `hamlet.txt` (0.2 MB) stays because integration tests load it |
| F18 | Publication removed by the migration |

## Try on a device before shipping

1. iPhone: jump back, pause and close during your own line, then play the saved
   takes. Each holds one attempt.
2. iPhone: connect AirPods in the middle of a line and finish the scene.
3. Android: take a call, and unplug headphones, while a line plays and while the
   app listens. It pauses and waits for Resume.
4. Android, at least two devices: a quiet speaker in a quiet room, a normal
   speaker with a fan or chatter, and a noisy room with nobody speaking. The
   levels in `lib/data/services/voice_level_detector.dart` were set on simulated
   sound only.
5. Refuse the microphone: it is asked for once. Follow the instructions, and
   come back.
6. Tap "Line?" twice: the line is spoken, then listening resumes.
7. Studio: tap Next while recording, re-record, try Keep new and Keep old, and
   check what a castmate hears.
8. Import a long scan, cancel, import again. Wait over a minute, then use "View
   page".
9. Edit a script on two devices, one offline. Reconnect and answer the question.
10. Delete a recording offline, reconnect, and check on a castmate's phone.
11. Signed out, open an invite, create an account, confirm the email, and join.
12. Reset a password from the app and set the new one in a browser.
13. Delete a test account that runs a production with another member.
14. Update a phone from build 168 that has takes and a script on it. Everything
    is still there.
15. Largest text size, landscape, VoiceOver and TalkBack on rehearsal, studio,
    hub and cast.
16. Studio, iPhone: take a phone call while recording. The recording ends, what
    was said is saved, and you are told.
17. Studio, Android: listen to a take to its end, then record again, also with a
    quick Play in between. The old take is not in the new one, and Stop is there.
18. Studio, Android: record while another app holds the microphone.
19. iPhone: refuse the microphone but allow speech recognition, and start a
    rehearsal. The app says that it cannot hear you.
20. Android, voices not downloaded: airplane mode, and start a rehearsal.
21. Open an invite link with the app closed, with the app open, and during a
    rehearsal, on iPhone, Android and Mac. It opens once and closes nothing.
22. iPhone: leave the app in the background for a long time after an invite, then
    open it with and without a new invite.
23. Change the password on another device while a rehearsal is open. It goes on;
    afterwards the app asks you to sign in, and the takes are still there.
24. Sign in on a phone with many takes and a slow connection. Record a line and
    delete another meanwhile; a castmate notices both soon. Send the app to the
    background and back, and cut the connection halfway.
25. Android: leave AI Models during the voice download and come back.
26. Mac: unplug the only microphone while the app is listening.
27. After the migration, with a test account: create a production, change its
    dialect, record a take, delete the account.
28. After deploying the web page: open it, sign in, type and save, in Safari on
    Mac and iPhone too.
