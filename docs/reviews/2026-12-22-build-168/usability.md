# Usability review — 2026-12-22 (build 168, commit 41143d0)

## Summary

The app is easy to like when the microphone works, the phone is a normal size and the lines are short. The demo production, resume-at-line, the OCR walk-through and most failure messages are well thought out. The problems are concentrated at the edges of the core loop. When speech recognition is missing, a line is long, or an invited actor has no account yet, the app stops working for that person, and in two of those three cases it says nothing useful.

Fix these first:

1. **U1:** if speech recognition is unavailable, rehearsal stops for good at the actor's first line. The app tells them to tap a control that does nothing.
2. **U2:** a long speech pushes the record button off the screen. This happens on Hamlet's first line in the bundled demo.
3. **U4:** an actor who opens an invite while signed out loses the invite when they tap Sign In.
4. **U5 and U6:** there is no password reset anywhere, and the published privacy policy promises an in-app account deletion that does not exist.

## Findings

Status labels: **Verified** means I rendered or ran it. **Confirmed by reading** means I traced the code but did not run it. **Judgment** means the behaviour is real but calling it a problem is my opinion. Effort: S is up to half a day, M is one to three days, L is longer.

| ID | Sev | Title | Status | Effort |
|---|---|---|---|---|
| U1 | P1 | Rehearsal cannot continue without speech recognition | Verified | S |
| U2 | P1 | Long lines cannot be recorded in the studio | Verified | S |
| U4 | P1 | Invite is lost when a signed-out actor taps Sign In | Verified | S |
| U5 | P1 | No password reset in the app or web editor | Confirmed by reading | M |
| U6 | P1 | Account deletion is promised but does not exist | Confirmed by reading | M |
| U3 | P2 | Web editor: switching productions loses edits | Verified (stubbed backend) | S |
| U7 | P2 | No help when an actor forgets a line; five seconds of silence moves on | Confirmed by reading; Judgment on severity | M |
| U8 | P2 | Main button is dead while paused; Restart and X act without warning | Verified (button); rest by reading | S |
| U9 | P2 | Tablet: sidebar items discard the hub | Verified | S |
| U10 | P2 | Tablet: script editor can only change text | Verified | M |
| U11 | P2 | Rehearsal and recording controls fail accessibility checks | Verified | M |
| U12 | P2 | Rehearsal bar and hub overflow on small phones and at large text | Verified | S |
| U13 | P2 | Landscape phones cannot import a script | Verified | S |
| U14 | P2 | Listening to a scene ends with "0% Score" in orange | Verified | S |
| U15 | P2 | Script editor: instant delete, no undo, one-way stage directions | Verified (mostly) | M |
| U16 | P2 | One tap on a small X removes a joined actor | Verified (local); cloud by reading | S |
| U17 | P2 | Recording studio: moving on or re-recording can lose a take | Confirmed by reading | M |
| U18 | P2 | Invites: no way to get the app, and a phone keypad for email | Confirmed by reading | S |
| U19 | P2 | Joining without choosing a role, or rehearsing without one, gives no warning | Verified (rehearsal); join by reading | S |
| U20 | P2 | "Save Your Performance" replaces studio takes without saying so | Confirmed by reading | S |
| U21 | P2 | Web editor on a phone: Productions and Sign Out are off-screen | Verified | S |
| U22 | P2 | Web editor: Tab is trapped and the move shortcut does not work | Verified | S |
| U23 | P2 | Web sign-up never mentions the confirmation email | Verified (stubbed backend) | S |
| U24 | P2 | Leaving an import throws away the OCR work | Confirmed by reading | S |
| U25 | P2 | Recordings: hidden delete, wrong re-record target, upload failure asks for a re-record | Confirmed by reading | M |
| U31 | P2 | OCR review highlight can stay on the previous line | Confirmed by reading | S |
| U26 | P3 | Mode names differ between the hub and rehearsal | Verified | S |
| U27 | P3 | Android headset tip describes a gesture that is not implemented | Confirmed by reading | S |
| U28 | P3 | Settings: one dead control, tuning jargon, "Sign Out" for guests | Confirmed by reading | S |
| U29 | P3 | Developer text and raw errors reach users | Confirmed by reading | S |
| U30 | P3 | Voice-model prompt returns on every open | Confirmed by reading | S |

---

## P1: blocks or derails a core task

### U1. Rehearsal cannot continue without speech recognition

**Who hits it.** Anyone who denied the microphone or speech permission, or whose device has no recogniser for the language. The other character speaks, then the actor's line comes up and nothing further can happen. About 17 seconds in, a message says "tap the forward arrow to advance past your lines". There is no forward arrow, because the main button is a microphone labelled "Speak".

**Cause.** When recognition is unavailable the line returns to `ready` (`lib/features/rehearsal/rehearsal_screen.dart:2536-2555`). In `ready` the main action calls `_processCurrentLine()` (`:1833-1834`), which reaches the same check and returns to `ready` again. The same loop follows a recogniser that ends early (`:2623-2635`) and a failed Android capture (`:3405-3421`).

**Evidence.** In cue mode as Hamlet I tapped Speak, Pause, Next, Resume and Speak. The line index stayed at 1 throughout. By reading, there is one way past on iPhone: the "next track" command from headphones or the lock screen calls `_advanceLine` directly (`:3206`). Nothing on screen mentions it, and Android has no equivalent (U27). See the left-hand render below and `repro-usability/c_deadend_test.dart`.

![No-speech dead end, and the dead Next button when paused](usability-img/rehearsal-no-speech.png)

**Fix.** Add a manual mode, and let the main button advance whenever it is on.

```dart
bool _manualAdvance = false; // set true in all three fallback paths above

case RehearsalState.ready:
  if (isMyLine && _manualAdvance) {
    _recordCurrentLineAttempt(skipped: true);
    _advanceLine(totalLines);
  } else {
    _processCurrentLine();
  }
```

- In that state show the label "Next line" and `Icons.skip_next`.
- Clear the flag at the start of each line only if recognition has become available, so a temporary failure recovers.
- Leave manual lines out of the score (see U14).
- Replace the two overlapping messages with one persistent strip above the controls: "Can't hear you. Say your line, then tap Next line." with a "Fix in Settings" button. The app has no way to open system settings today, so that button needs a small plugin or channel call.

**How to check.** Run `c_deadend_test.dart`. The index should rise by one for each tap. On a device, deny speech recognition and play a scene to the end.

### U2. Long lines cannot be recorded in the studio

**Who hits it.** Any actor with a long speech. In the bundled demo, Hamlet's first line is "To be, or not to be". The text fills the screen and the record, Previous, Skip and Next buttons are all below the edge. The screen does not scroll, so the actor cannot record that line or move past it.

**Cause.** The line sits in a fixed `Column` between two `Spacer`s (`lib/features/recording_studio/recording_studio_screen.dart:333-358`), and `_buildCurrentLine` (`:471`) has no height limit.

**Evidence.**

| Layout | Overflow |
|---|---|
| Phone, 390x844 | 1,041 px |
| Small phone, 320x568 | 1,797 px |
| Phone at double text size | 6,078 px |
| Landscape, 740x360 | 715 px |
| Tablet, 800x1280 | none |

![The same screen with a long line and a short line](usability-img/studio-long-line.png)

**Fix.** Scroll the text and pin the controls. Replace the two `Spacer`s and the line with:

```dart
Expanded(
  child: LayoutBuilder(
    builder: (context, box) => SingleChildScrollView(
      key: ValueKey(currentLine.id), // start each line at the top
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: box.maxHeight),
        child: Center(child: _buildCurrentLine(context, currentLine, charColor)),
      ),
    ),
  ),
),
```

In landscape, also hide the context lines so some text remains visible. A reader still has to scroll while recording, so an auto-scroll or a "record in parts" option would be a sensible follow-up.

**How to check.** Render the demo's first Hamlet line at 320x568 and at double text size. Assert there is no overflow and that the record button is inside the screen.

### U4. Invite is lost when a signed-out actor taps Sign In

**Who hits it.** An actor who chose "Continue without account" and later taps the invite link. The join screen says they need an account. They tap Sign In, authenticate, and land on Home with no code, no production and no role. They have to find the message again.

**Cause.** The join screen copies the pending invite into its own fields and clears it straight away (`lib/features/join/join_production_screen.dart:46-60`), before checking for a session. Sign In then replaces the screen (`:126-131`), and those fields go with it. The auth flow does honour a pending invite, but by then there is none. A person who has never passed the auth screen is not affected, because the invite is still pending when they sign in.

**Evidence.** After opening an invite as a guest the pending invite is `null`, and it is still `null` on the auth screen. See `d_flows_test.dart`, "guest opens invite".

![Join screen for a guest, then the sign-in screen with no trace of the invite](usability-img/join-signed-out.png)

**Fix.** Return early from `_checkPendingJoin` when nobody is signed in, and leave the invite pending. Clear it only after the production lookup succeeds. Then:

- Show the invite on the auth screen: "You're invited to play Ophelia. Sign in or create an account to join."
- Default that screen to **Create account** when an invite is pending, because most invited actors are new.
- Use a neutral card instead of the red error colour. Nothing has gone wrong.
- Keep a manually typed code through sign-in in the same way.

**How to check.** The same test should show the invite still pending at `/auth`, and `/join` prefilled after sign-in.

### U5. No password reset in the app or web editor

**Who hits it.** Anyone who forgets a password. New passwords need at least 12 characters (`lib/features/auth/auth_screen.dart:29`) and there is no show-password button, so mistakes are likely. The result is "Wrong email or password." and no way forward. Shared recordings and cast membership are tied to the account.

**Cause.** There is no reset call or screen in `lib/`, `supabase/` or `web-editor/`. The sign-in panel in the web editor contains no "forgot" or "reset" text either.

**Fix.**

- Add "Forgot password?" under the password field in both places. It should call `resetPasswordForEmail(email, redirectTo: …)`.
- Host the "Choose a new password" page in the web editor, which already has a public address. That avoids depending on app links, which are still pending in M1 of `docs/INVITE_ONBOARDING_PLAN.md`.
- Show the same reply whether or not the account exists: "If that email has an account, we've sent a reset link."
- Add a show-password eye button.

**How to check.** In a test project, reset a password from a phone with the app installed and from one without it.

### U6. Account deletion is promised but does not exist

**Who hits it.** Anyone who wants to leave, and possibly an app reviewer. `docs/support.html:50` says "To delete your account and all cloud data, go to Settings." `docs/privacy-policy.html:59` says accounts can be deleted "at any time from within the app". Settings offers only Sign Out (`lib/features/settings/settings_screen.dart:427-432`).

**Why it matters.** The policy is inaccurate today. Apple also requires apps that let people create accounts to offer deletion in the app (guideline 5.1.1(v)).

**Fix.** Add "Delete account" under Account in Settings, backed by a server function that removes the user's recordings, memberships and sign-in record. The hard question is productions they organise. I suggest listing them and offering two choices: hand over to a cast member, or delete for everyone. Proposed copy:

> **Delete your account?** Your recordings will be removed from every cast. These productions will be deleted for everyone: Hamlet, Macbeth. This can't be undone.

Until it ships, change both pages to give a contact address for deletion requests. `docs/support.html:32` also says you can "paste text directly" when importing, which is not possible either.

**How to check.** Delete a test account, then confirm that it cannot sign in and that a castmate no longer receives its recordings.

---

## P2: real friction

### U3. Web editor: switching productions loses edits

**Read this with R7 in the reliability review.** Under the migrations in this repo the server refuses every web editor save, so today *all* edits made there are lost, not only the last few seconds. The same rules also block the script erasure described below. Both problems here come back as soon as saving is repaired, so fix them in the same change.

**Who hits it.** An organizer with more than one production who makes a change and moves straight to another. There are two outcomes:

- **Usual:** anything changed in the last five seconds is lost. There is no prompt, although the indicator says "Unsaved".
- **Rare, and only if the server accepts direct writes:** if the autosave timer fires while the next production is loading, the editor deletes that production's script. It then tries to save the old script in its place, which the database rejects. The organizer sees an empty import screen for a script that existed a moment ago.

**Cause.** `selectProduction` changes `currentProductionId` before its first `await` (`web-editor/index.html:1987-1988`) while the old `scriptLines` and `isDirty` are still in place. The timer (`:1811-1818`) then calls `saveToCloud`, which deletes by the new ID and inserts the old rows (`:2287` onward). The only unsaved-changes guard is for closing the page (`:3994-3997`). Sign Out has the same gap for recent edits.

**Evidence.** I ran the page in Chromium against an in-memory backend that enforces the primary key on `script_lines`.

- Quick switch: no dialog, no write, and the edit was missing from the first production.
- Slow switch (1.5 seconds per request, second production opened about 4 seconds after the edit): `delete script_lines 12`, then the insert was rejected as a duplicate key. The second production was left with 0 lines.

The stub has no access rules, so it accepts writes that the current migrations refuse. The real backend was never contacted. Script: `repro-usability/web_editor_ux.js`.

**Fix.** Save before leaving, and never let a save use a production ID that does not belong to the lines in memory.

```js
async function leaveProduction() {
  clearTimeout(autoSaveTimer);
  if (isDirty) await saveToCloud(true);
  return !isDirty || confirm("Your last changes couldn't be saved. Leave without them?");
}
```

- Call it from the Productions button and from Sign Out.
- In `selectProduction`, load into local variables and assign the ID, title, lines and `isDirty` together at the end.
- Show a loading state while the request runs.
- Longer term, replace delete-then-insert with one server-side transaction, so a failed save can never leave an empty script.

**How to check.** Run `node web_editor_ux.js <absolute path to index.html> <output folder>`. The first production should hold the edit and the second should keep its 12 lines.

### U7. No help when an actor forgets a line; five seconds of silence moves on

**Who hits it.** Every actor who is still learning, especially with "Hide my lines" on. There is no way to ask for the line, see the first few words, or hear it. If they pause for five seconds to think, the app records the attempt and plays the next cue without a word of explanation.

**Cause.** Hidden lines show only "Say your line..." (`rehearsal_screen.dart:1405-1416`). The silence timer is fixed at five seconds (`:132`) and advances with whatever score it has (`:2924-2979`). It explains itself only when the room is noisy.

**Why I rate it highly.** Forgetting is the moment the app exists for. In a rehearsal room the actor calls "Line!" and somebody prompts them. Letter-reveal and progressive text-hiding appear among competitors in `docs/competitive-analysis.md`.

**Fix.**

- While the app is listening, show a **Line?** button beside the main one. The first tap shows the first three words. The second shows the whole line and reads it aloud, then listens again. Mark the line as "prompted" in history.
- On silence, offer the prompt first ("Need a prompt?") and move on only after a further wait.
- Add a setting called "If I go quiet": *Prompt me*, *Move on*, *Wait for me*. *Move on* keeps today's behaviour for people who rehearse hands-free.

**How to check.** With lines hidden, stay silent. The prompt should appear before the scene moves.

### U8. Main button is dead while paused; Restart and X act without warning

- **Dead button.** While paused, the large highlighted button reads "Next" and does nothing (`:1827-1829`, `:1853-1855`). I tapped it three times and the index stayed at 0. The control that works is the small grey one labelled "Resume".
- **Restart.** It sits directly beside the main button and returns to the top at once. It clears the saved position and the session's scores (`:1790-1795`, `:3055-3073`).
- **X.** It leaves at once (`:992-1000`). The position is kept, which is good. Takes captured in that session are not offered for saving and no history entry is written, because both happen only when a scene completes (`:2070-2073`).

**Fix.**

- When paused, make the main button "Resume" with a play icon, and let the small one become "Next".
- After Restart, show "Back to the top" with an **Undo** action that restores the index and attempts. This is faster than a dialog mid-rehearsal.
- On X, if any takes exist, reuse the existing "Save Your Performance?" dialog. Save a partial session to history as "stopped at line 14 of 42".

**How to check.** `b_rehearsal_test.dart` covers the paused button. Add cases for Restart then Undo, and for X with one captured take.

### U9. Tablet: sidebar items discard the hub

**Who hits it.** Everyone at 600dp or wider, including Fire tablets and phones in landscape. They open Edit Script from the sidebar, press Back, and land on Home instead of the production.

After **joining** a production it is worse, because the hub is then the only page. Tapping any sidebar item removes the last page. In a debug build that raises an assertion and leaves a blank screen. I could not run a release build, where assertions are off, so treat that part as unknown there.

**Cause.** Every item calls `Navigator.pop(context)` to close the drawer (`lib/features/production_hub/production_hub_screen.dart:697-777`). On wide screens `ResponsiveScaffold` shows the drawer as a fixed sidebar (`lib/core/responsive.dart:34`), so there is no drawer to close and the pop removes the page itself.

**Evidence.** Route stack on a tablet: `/ > /production` becomes `/ > /editor`. On a phone it correctly becomes `/ > /production > /editor`. After joining, the stack is empty. See `d_flows_test.dart` and `e_only_page_test.dart`.

**Fix.** Close the drawer only when one is open, in one shared helper:

```dart
void _go(BuildContext context, String route) {
  final scaffold = Scaffold.maybeOf(context);
  if (scaffold?.isDrawerOpen ?? false) scaffold!.closeDrawer();
  context.push(route);
}
```

`context` must come from inside the drawer (use a `Builder`). Also replace `context.go('/production')` after joining (`join_production_screen.dart:598`) with `go('/')` followed by `push('/production')`, so that Back works.

The join screen has a related fault. When a link opens it as the only page, its back arrow calls `context.pop()` (`:77-80`) and nothing happens. Use `context.canPop() ? context.pop() : context.go('/')`.

**How to check.** Both test files should show `/production` below the pushed page.

### U10. Tablet: script editor can only change text

**Who hits it.** Organizers who move to a tablet because it is better for editing. Selecting a line shows its text and a Save button. They cannot change the character, the line type, split or delete, all of which a phone can do. The Reorder button shows "Long press and drag to reorder", but the list cannot be dragged.

**Cause.** The wide layout builds a plain `ListView` (`script_editor_screen.dart:395-455`) and `_buildDetailPanel` (`:490-600`) has only a text field. Selecting another line also discards unsaved text without asking.

**Evidence.** At 800x1280: no split, delete, type or character controls, one reorder banner, and no reorderable list.

![Tablet editor in reorder mode](usability-img/tablet-editor.png)

**Fix.** Extract the body of the phone edit sheet into one `LineEditor` widget and use it in both places. Build the wide list with the same `ReorderableListView` branch the phone uses. This overlaps with open decision 1 in `docs/OPEN_DECISIONS.md`. A shared widget means either choice is built once, so I would do this first and settle the compact or full question inside it.

**How to check.** Extend the "tablet editor" test to expect all four controls and a working drag.

### U11. Rehearsal and recording controls fail accessibility checks

**Who hits it.** Screen-reader users, people with low vision or limited dexterity, and anyone in a dark wing. I ran Flutter's built-in guideline checks on eight screens (`f_a11y_test.dart`).

| Screen | Result |
|---|---|
| Rehearsal | FAST is 54x18 and the tip's close button is 16x16, against a 48x48 minimum. X has no label. None of the four main controls is announced as a button. |
| Rehearsal contrast (4.5 needed) | "Back 3" 2.41, "FAST" 2.65, tip 3.16, status chip 3.90, "Restart" 4.19 |
| Recording studio | The record button has no label and is not announced as a button. X has no label. |
| Hub | Unselected act chips measure 1.99 for contrast. |
| Home, Settings, Cast, Import | Unlabelled icon buttons. Across `lib/`, 24 icon buttons have no tooltip. |
| Sign in | Tagline 4.07, footnote 3.57 |

Some contrast failures are on disabled controls such as "Back 3" at the first line. Those are exempt from the usual standard, but they are still hard to read.

**Cause.** The controls are bare `GestureDetector`s with 9 to 10 px text (`rehearsal_screen.dart:1068-1107`, `:1872-1900`; `recording_studio_screen.dart:613-633`). `lib/` has no `Semantics` widget and no live region, so a change from "their line" to "your turn" is never announced.

**Fix.**

- Build `_controlButton` and `_circleButton` on `IconButton` or `InkResponse`, wrapped in `Semantics(button: true, label: …)`. Use at least 48x48 and 12 px labels.
- Add a `tooltip` to each icon-only button. It doubles as the spoken label.
- Announce turns with `Semantics(liveRegion: true, child: …)` on the status chip. Keep it to "Your line" and "Listening", so the screen reader does not talk over the scene.
- Raise secondary greys to `Colors.grey[400]`.
- `showAutoToast` (`lib/core/toast.dart`) hides messages on a timer even for people using accessible navigation. The reason in its comment is fair for plain messages. Exempt those with an action button, because the button can disappear before it can be reached.

**How to check.** Turn `f_a11y_test.dart` into real expectations for these screens.

### U12. Rehearsal bar and hub overflow on small phones and at large text

**Who hits it.** Small-phone users and anyone who has increased their system text size.

- **Rehearsal top bar.** The scene title is cut to "ACT III…" at 390 px. It disappears at 320 px and in hidden-lines mode. The status and percentage run off the edge at 320 px (12 px over, or 55 px with the BLIND badge) and at double text (23 to 91 px over).
- **Hub.** Scene locations overflow by 37 px at 320 px and by up to 219 px at double text. Mode names wrap as "List/en" and "Rea/d", and act chips are clipped.

![Rehearsal top bar at four settings](usability-img/rehearsal-topbar.png)

![Hub on a small phone and at double text size](usability-img/hub-small-and-large-text.png)

**Cause.** Eight fixed-width items share one row (`rehearsal_screen.dart:985` onward). The location `Text` in the hub is not in an `Expanded` (`production_hub_screen.dart:581-597`).

**Fix.**

- Hub: wrap the location in `Expanded` with `overflow: TextOverflow.ellipsis`. Remove icons from the segmented button below 360 px or above 1.3x text. Let the chip row take its natural height.
- Rehearsal: keep X, title, status and percentage in the bar. Move text size and FAST behind one "Aa" button that opens a small sheet. That also fixes FAST's tap size in U11.

**How to check.** `a_renders_test.dart` and `b_rehearsal_test.dart` print each overflow. Both should print none.

### U13. Landscape phones cannot import a script

**Who hits it.** Anyone holding the phone sideways. The app allows it on both platforms. On the import screen "Import Text File" is cut in half, "Import Markdown" and "Import PDF" are off-screen, and the page does not scroll.

**Cause.** A fixed `Column` (`lib/features/script_import/script_import_screen.dart:140-190`) that overflows by 168 px at 740x360. On Home, the two stacked buttons cover the cards in landscape, and at 320 px they cover the last card's text.

![Import and Home in landscape](usability-img/landscape.png)

**Fix.** Wrap the import column in a `SingleChildScrollView`. Put **Import PDF** first as the filled button, because most scripts arrive as PDFs. On Home, add about 160 px of bottom padding to the list, or use one button with a two-item menu. Locking phones to portrait would hide both problems, but actors do prop phones sideways on a music stand, so I would fix the layout.

**How to check.** Render both screens at 740x360 and scroll to the last item.

### U14. Listening to a scene ends with "0% Score" in orange

**Who hits it.** Everyone who uses Listen, and anyone who starts without a character. They hear the whole scene and get "0% Score, 0/42 Lines", which reads as failure.

![No character chosen in the hub, and the result after the scene plays through](usability-img/listen-complete.png)

**Cause.** The score is an average over attempts, and with no attempts it is 0 (`rehearsal_screen.dart:1544-1552`). The line total counts every line in the scene, not the actor's own (`:916-920`). The history entry already counts only the actor's lines (`:3662-3664`), so the two screens disagree. A perfect run as Hamlet would therefore show 12 of 42.

**Fix.** With no attempts, show only the time and "You listened to 42 lines", with "Now rehearse it" as the main button. Otherwise count only the actor's own lines: "10 of 12 lines matched". When speech recognition was off, say "Not scored".

**How to check.** Assert that no "Score" label appears after Listen, and that the denominator equals the actor's own line count.

### U15. Script editor: instant delete, no undo, one-way stage directions

- **Delete** removes the line at once, with no confirmation and no undo (`script_editor_screen.dart:962-973`, `:1041-1063`). In the test, 121 lines became 120 with no dialog and no message.
- **Stage directions are one-way.** Changing a line to Stage Direction clears its character (`:1229-1248`). Stage directions and headings do not respond to taps (`:722-755`), so a mistake cannot be corrected or removed on a phone. Verified. Scripts from OCR contain many wrongly classified lines, so this comes up often.
- **Prev and Next** in the edit sheet replace the text field and drop unsaved typing (`:1008-1017`). By reading.
- **Split** closes silently if the cursor was never placed (`:1283-1289`). By reading.

**Fix.** Keep the previous `ParsedScript` before each change and show "Line deleted" with **Undo** for six seconds. One helper can cover delete, type change, split, merge and rename. Make stage directions and headings open the same edit sheet. Save on Prev and Next if the text changed. Disable Split until the cursor is inside the text.

**How to check.** `d_flows_test.dart`, "editor sheet": reopening a stage direction should show the sheet, and Undo should restore 121 lines.

### U16. One tap on a small X removes a joined actor

**Who hits it.** An organizer scrolling the cast list. Beside each assigned actor is a grey 16 px X with no label. One tap removes the assignment. For an actor who has joined, it also deletes their membership in the cloud.

**Cause.** `cast_manager_screen.dart:739-743` calls `_unassignRole` (`:958-991`) directly.

**Evidence.** The button measures 40x40 and has no tooltip. After one tap there were no members, no dialog and no message. The cloud deletion is by reading, because the test runs signed out.

**Fix.** Ask first when the actor has joined: "Remove Sam from HAMLET? They'll lose access to this production." with **Remove** and **Cancel**. For a pending invite, remove at once and offer Undo. Add the tooltip "Remove from role".

**How to check.** "cast: X" in `d_flows_test.dart` should find a dialog.

### U17. Recording studio: moving on or re-recording can lose a take

- **Moving while recording.** Previous, Skip and Next stay enabled during a recording (`recording_studio_screen.dart:579-611`). `_goToLine` (`:847-860`) stops the timer and clears the path, but it never stops the recorder. The take is dropped and the microphone keeps running.
- **Re-recording** writes over the existing file straight away (`:661-673`). A bad second attempt destroys a good first one.
- **Microphone refused** shows "Microphone permission required" (`:644-651`) with no way to act on it.
- **Skip and Next** do the same thing.

I did not run these, because the test host has no recorder. R12 in the reliability review covers the overwriting in more detail.

**Fix.** Make Next during a recording mean "stop, save, move on", which is what an actor working through a scene wants. Record to a temporary file and replace the old take only after a successful stop. Then offer "Keep new" or "Keep old". Replace the permission message with an explanation and an Open Settings button. Remove Skip, and start at the first unrecorded line instead of line 1.

**How to check.** On a device, tap Next while recording. The take should be saved and the system microphone indicator should turn off.

### U18. Invites: no way to get the app, and a phone keypad for email

- The invite text contains only a `castcircle://` link and a code (`cast_manager_screen.dart:994-1026`). For someone without the app, that link does nothing. The variant without a code says "Download the app to get started" and gives no link.
- The "Phone or email" fields use the phone keypad (`cast_manager_screen.dart:852`, `bulk_cast_setup_screen.dart:238`). On an iPhone that keypad has no letters, so an email address cannot be typed.
- In bulk setup, a failed contact picker shows nothing (`:256-262`).

**Fix.** M1 in `docs/INVITE_ONBOARDING_PLAN.md` is the right long-term answer and needs a domain. Two parts need no domain and can ship now. First, add the store links to the text:

> You're invited to play OPHELIA in "Hamlet" on CastCircle.
> 1. Get the app: iPhone <link> · Android <link>
> 2. Open it, tap Join Production and enter **ABC234**
> Already have it? Tap castcircle://…

Second, use `TextInputType.emailAddress`, which can also type digits, or split it into two fields. The fuller invite sheet at `:1028-1205` has no caller, so wire it in or delete it.

**How to check.** Send an invite to a phone without the app and follow only what the message says.

### U19. Joining without choosing a role, or rehearsing without one, gives no warning

- **Joining.** The screen says "Pick your character:" but lists only roles the organizer has already assigned (`join_production_screen.dart:325-330`). If there are none, only "Join without a character" appears. The Join button needs only a name, so tapping it with nothing selected joins without a role and says nothing (`:465-467`).
- **Rehearsing.** With no character chosen, tapping a scene starts it anyway (`production_hub_screen.dart:533-536`). In Read mode the whole scene played, the actor was never given a turn, and it ended with 0% (see the U14 image).

**Fix.** When joining, require a choice. If no roles are offered, say "Your director hasn't assigned roles yet. Join now and pick yours in the production." In the hub, if the mode is not Listen and no character is set, open the picker first ("Who are you playing?") with "Just listen" as an option.

**How to check.** In `d_flows_test.dart`, the "no character" case should show the picker.

### U20. "Save Your Performance" replaces studio takes without saying so

**Who hits it.** An actor who has carefully recorded lines and then rehearses. The dialog offers to save the captured lines "as your recorded lines" (`rehearsal_screen.dart:3536-3565`). Accepting replaces any existing take for those lines on the device, and queues the new one for the cast (`:3570-3620`).

It also includes lines that moved on through silence or a low score. Any capture longer than half a second qualifies (`:3492-3496`), so castmates may receive a pause or a fumbled attempt. By reading. R11 in the reliability review covers the same dialog, including two ordering faults in the save loop.

**Fix.** Default to lines that matched and have no recording. Offer the rest as a choice: "Save 9 new lines. 3 of your existing recordings would be replaced." with a **Replace these too** checkbox, off by default.

**How to check.** Record a line in the studio, fumble it in rehearsal and save. The studio take should survive.

### U21. Web editor on a phone: Productions and Sign Out are off-screen

At 390 px the Productions button sits at x=785 and Sign Out at x=885. The page hides its overflow, so a swipe does not reach them. The character sidebar is hidden as well (`web-editor/index.html:1284-1286`), so renaming and merging characters are unavailable. Buttons are 26 px tall. This matters because Settings and the app's editor both share the web editor's link from the phone.

![Web editor at 390 px](usability-img/web-editor-phone.png)

**Fix.** Below 768 px, hide the counts and email. Move Import, Export, Productions and Sign Out into a "More" menu. Keep the Characters button and open the sidebar as an overlay. Set a 44 px minimum height. If phones are not a target, say so on the page: "This editor works best on a computer."

**How to check.** The script prints each button's position. None should say OFF-SCREEN or NOT RENDERED.

### U22. Web editor: Tab is trapped and the move shortcut does not work

- Tab and Shift+Tab always move the line selection (`:3954-3965`). After 30 presses the focus had not left the page body, so toolbar buttons cannot be reached by keyboard.
- The advertised Alt+Up and Alt+Down shortcuts never run. The plain arrow-key checks come first and return (`:3922-3945`). In the test, the selection moved and the line did not.
- "Create Account" on the sign-in screen is a link with no `href`, so the keyboard cannot reach it.

**Fix.** Delete the two Tab branches, since the arrow keys already do that job. Put the Alt checks above the plain arrow checks. Use a `<button>` for the account link. Give each script row `tabindex="0"`, or one roving tab stop for the list.

**How to check.** The script's "Alt+Down" and "30 Tab presses" lines cover both.

### U23. Web sign-up never mentions the confirmation email

After sign-up, `doAuth` goes straight to the productions screen even when the server returns no session, which is what happens while an email is unconfirmed (`:1879-1900`). The person sees "No productions yet", and creating one will fail. The app handles this case well with its own panel. I verified the screen flow against a stub that returns no session.

**Fix.** If `result.data.session` is null after sign-up, show "Check your email. We sent a link to name@example.com. Open it, then sign in here." with a Resend button.

**How to check.** The script's sign-up line should report that confirmation is mentioned.

### U24. Leaving an import throws away the OCR work

Reading a scanned script can take minutes. On the preview, the Back arrow (`script_import_screen.dart:91-94`) and **Re-import** (`:327-334`) discard the result at once. "Re-import" sits beside Accept and sounds like a retry. While OCR runs the screen shows the page count, which is good, but there is no Cancel button. In the OCR review screen, Remove has no undo. By reading.

**Fix.** Ask before discarding: "Discard this import? You'll need to scan the PDF again." with **Keep** and **Discard**. Rename the button "Choose a different file". Add Cancel to the progress view. Give Remove an Undo.

**How to check.** Press Back on the preview. The dialog should appear, and Keep should leave the preview unchanged.

### U25. Recordings: hidden delete, wrong re-record target, upload failure asks for a re-record

- Swiping is the only way to delete (`lib/features/recording_studio/recordings_browser_screen.dart:344`), and nothing on screen says so.
- The Re-record button opens the character picker (`:483-488`) and not that line. The actor must choose the character and step through to it.
- When an upload fails for good, the message says "re-record the line" (`lib/providers/production_providers.dart:996-1007`). The recording on the phone is fine. `retryNow()` exists in `lib/data/services/sync_queue.dart:669`, but nothing calls it. The message lasts eight seconds, and the list has no marker for takes that never reached the cast.

**Fix.** Add a row menu with Play, Re-record and Delete. Pass the line ID to the studio. Show "Not shared yet" on takes with no `remoteUrl`, plus a "Retry uploads" button that calls `retryNow()`. Change the message to: "Couldn't share your OPHELIA recording. It's safe on this phone." with a **Retry** action.

**How to check.** Force five upload failures, then tap Retry. The take should upload without re-recording.

---

### U31. OCR review highlight can stay on the previous line

**Who hits it.** An organizer working through flagged lines after an import. When the next flagged line is on the same page, the highlight stays on the line they have just finished, so they may compare the text with the wrong part of the scan.

**Cause.** `PdfPageView.didUpdateWidget` reacts only to a new file or page (`lib/features/script_import/pdf_page_view.dart:88-98`), and `_locateHighlight` runs only after a render (`:164`, `:241`). Both review layouts keep one viewer alive across lines (`ocr_review_screen.dart:374-380`, `:771-777`), so a new `highlightText` on the same page is ignored. The script editor creates a new viewer for each line and is not affected. By reading; it was not rendered.

**Fix.** The page's OCR result is already cached, so this is cheap:

```dart
} else if (oldWidget.highlightText != widget.highlightText ||
    oldWidget.lineOnPage != widget.lineOnPage) {
  _locateHighlight(_currentPage);
}
```

If the user has paged away from the line's page, return to it first. `_locateHighlight` also needs a request counter: with two lookups in flight for the same page, the slower one would otherwise win.

**How to check.** Review two flagged lines on one page. The highlight should move with each.

---

## P3: polish

### U26. Mode names differ between the hub and rehearsal

The hub's **Listen** mode shows a **READ** badge in rehearsal, and the hub's **Read** mode shows no badge (`production_hub_screen.dart:375-385`, `rehearsal_screen.dart:1118`). An actor who picked Listen sees READ and reasonably thinks they chose wrongly. "Hide my lines" also becomes "BLIND". **Fix:** define the label once on `RehearsalMode` and use it in both places: LISTEN, READ, CUE, and LINES HIDDEN. Add one line under the selector describing the chosen mode, for example "Cue: only your lines and the one before". **Check:** each mode shows the same word on both screens.

### U27. Android headset tip describes a gesture that is not implemented

Rehearsal tells Android users to "Tap your headset button to jump back to your last cue" (`rehearsal_screen.dart:1736-1740`). The Android media-control plugin is a stub (`android/app/src/main/kotlin/com/tiltastech/lineguide/StubPlugins.kt:43-53`). **Fix:** show the tip only on iOS until it works. That also gives small Android phones a little more script. **Check:** the tip is absent on Android.

### U28. Settings: one dead control, tuning jargon, "Sign Out" for guests

- "Jump-back trigger" is saved but never read outside Settings, and it lists raw code names (`settings_screen.dart:253-267`). Remove it.
- "Match threshold", several millisecond sliders and debug screens sit beside everyday options. Move them under "Advanced" and offer "How strict: Relaxed, Normal, Exact".
- Guests see "Sign Out" (`:427-432`) and have no "Sign in" here. Show "Sign in or create an account" to them. Ask signed-in users to confirm.

**Check:** a guest can reach the sign-in screen from Settings in one tap.

### U29. Developer text and raw errors reach users

- Join, unknown code: "(signed in: true)" (`join_production_screen.dart:389-392`).
- Import: "Add google_mlkit_text_recognition to pubspec.yaml" (`script_import_screen.dart:889`).
- Sign-in: the raw exception text as a fallback (`auth_screen.dart:403`, `:427`).
- About: version 0.1.0, while the build is 0.1.1+168 (`home_screen.dart:892`). Settings reads the real version, so reuse that.
- Delete dialog: warns about "the ENTIRE cast" and the "cloud copy" for productions that exist only on this phone (`home_screen.dart:860-868`). For those, say "Delete Hamlet from this phone?"
- Opening a production whose script has not arrived sends a joined actor to the import screen (`home_screen.dart:345-352`). Say "Your director hasn't added the script yet" instead.
- iOS location prompt text mentions "a third-party library" (`ios/Runner/Info.plist:58-59`).

**Fix:** keep the detail in the debug log and show one plain sentence plus an action. **Check:** search `lib/features` for `$e` inside `Text(`.

### U30. Voice-model prompt returns on every open

The hub shows the download dialog half a second after it opens whenever models are missing (`production_hub_screen.dart:198-221`), although a banner already says the same thing (`:275` onward). Tapping "Later" is not remembered. **Fix:** remember it and rely on the banner. **Check:** tap Later, leave and reopen. Only the banner should appear.

---

## Journey walkthroughs

Tap counts come from the code and renders. They leave out typing, permission prompts and file pickers.

1. **New solo user to first line, using the demo.** Roughly seven to nine taps: continue without an account, step through four welcome pages, open the demo, dismiss the voice-model prompts, tap a scene. The demo picks a character for them. Playback then starts by itself. This is a good first run. It fails at the first line if speech permission is refused (U1). With their own script instead of the demo, the scene plays without them if they miss the character picker (U19).
2. **Organizer imports, cleans up and invites.** Import and the page-by-page OCR check work well on a phone. The weak points are leaving the preview (U24), stage directions (U15) and switching to a tablet (U10). Bulk cast setup saves many taps, but the invite text and keypad let it down (U18).
3. **Actor receives an invite.** Signed in: tap the link, confirm the name, join. Three taps, and it is good. Guest with the app: the invite is lost (U4). Without the app: the link is dead and the message has no store link (U18).
4. **Actor rehearses and recovers.** Matching, pausing on interruption (iPhone) and resuming at the right line are thoughtful. For a misheard line, Skip works while the app is listening. The gaps are forgetting a line (U7), the paused button (U8) and no recogniser (U1).
5. **Actor records, castmate hears.** Quick for short lines: record, stop, next. Impossible on a phone for long ones (U2). If an upload fails, the actor is told to do the work again (U25).
6. **Offline.** Productions, scripts, downloaded takes and rehearsal are stored on the device. Pending invites and uploads retry later (uploads up to five times), and deleting a shared production is refused with a clear reason. The weak point is not being able to see which recordings are still waiting to upload (U25).

## What works well

- The bundled demo means nobody needs a script or an account to try the app.
- Rehearsal resumes at the right line after leaving or a crash. On iPhone it also pauses when a call comes in or headphones disconnect (Android does not; see R27).
- The OCR walk-through shows the scanned page beside each uncertain line.
- Copy about shared data is precise, such as "Castmates who already downloaded it keep theirs". Ownership labels on Home are clear.
- Failures mostly speak up: offline deletes, stale cast data and failed invites all explain themselves, some with Retry.
- The app's email-confirmation panel handles sign-up properly and can resend the email.
- The voice download can be skipped, and system voices take over.
- At double text size, Settings, History, Characters, Scenes, Join, Import and Cast all remain usable.
- The web editor has undo and redo, search and a visible save state.

## Suggested fix order

1. **This week, small and high value:** U1, U2, U4, then U9, U14 and U31. Each is contained, and most already have a test here that fails today.
2. **Next release:** U6 and U5. Correct the two web pages immediately, because that needs no release. Add U18's store links and keyboard change, plus U16, U13, U12 and U8.
3. **Then the learning loop:** U7, U19, U20 and U17. This is where the app can do most for actors.
4. **Editor pass:** U10 and U15 together through a shared line editor, then U24.
5. **Accessibility pass:** U11, with the guideline checks kept as tests.
6. **Web editor pass:** U3, U21, U22 and U23, together with R7. Until saving works, the rest matters little.
7. **Tidy-up:** U25 to U30.

## Coverage and limits

**Later edits.** U31 was found during the performance review. U3 was moved from P1 to P2 after comparing it with R7.

**Method.** I read the screens under `lib/features`, except those listed below, and the web editor. I rendered the real app with its real router at five settings: 320x568, 390x844, 390x844 at double text, 740x360 and 800x1280. I walked the main flows in widget tests and ran the web editor in Chromium. Test files are in `repro-usability/`. Copy the `.dart` files to `test/ux/` to run them, from the repo root. Images go to `build/ux-shots`. Most of them print results and do not assert, so read the `RESULT` lines.

**Limits of the renders.**

- They ran on Linux with stand-ins for speech, voices and the microphone. Layout, navigation and state are real. Sound, recognition accuracy, permission dialogs, VoiceOver, TalkBack and real Fire tablets were not tested.
- For the renders only, my copy of the app names the Roboto font on button labels, because test builds otherwise draw them as boxes. No other app code was changed for these results. Exact overflow figures may differ by a few pixels on iPhones.
- Striped yellow bars mark overflow in test builds. In a release the content is simply cut off.
- The web backend was an in-memory stand-in. No live service was contacted.

**Not covered.** The voice configuration code (rendered but not reviewed in depth), the validation panel, the cloud sync dialog, the debug screens, the PDF page viewer and the store screenshots in `docs/screenshots`. I did not assess localisation beyond noting that the interface is English only. The app is also dark only. I left both out of the findings because they are product choices.

**Network.** The environment blocked external hosts, including Flutter's analytics address. Nothing the review needed was missing as a result.

**Decided items.** I did not reopen App Check, which `docs/OPEN_DECISIONS.md` records as decided.
