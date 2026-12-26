# Reliability review — 2026-12-22 (build 168, commit 41143d0)

## Summary

The app has had a lot of careful reliability work, and it shows in the SQL migrations, the upload queue, and the way failures are logged. The remaining problems sit mostly at the joins between parts: the Dart rehearsal screen and the iOS recorder, the app and the server's row limit, the editor and its autosave, and the web editor and the current database schema. Several of them lose user work without any message, so I would not call the current build safe for a real production with a full-length script until the first three below are fixed.

Fix first:

1. **R1**: scripts over 1,000 lines are cut off when loaded from the cloud, and the next edit deletes the missing lines for everyone.
2. **R2**: on iOS, leaving or jumping during your own line leaves the recorder open. Later takes are lost or saved under the wrong line.
3. **R3**: a script edit is lost if you leave the editor within about a second.
4. **R4 and R5**: a script push that fails is not retried on its own, and deleting one recorded line blocks all later pushes.
5. **R7**: the web editor the app links to can no longer save anything.

## Findings at a glance

"Verified" means I reproduced it by running code. "Confirmed by reading" means I traced the full path in the source but did not run it. "Suspected" means one named fact still needs checking. Effort: S is under a day, M is one to three days, L is longer.

| ID | Severity | Title | Status | Effort |
|---|---|---|---|---|
| R1 | P0 | Scripts over 1,000 lines are truncated, then the tail is deleted from the cloud | Verified (local server at the repo's row limit) | S–M |
| R2 | P0 | iOS recorder stays open after leaving, jumping or pausing on your own line | Verified in Dart; Swift side by reading | S |
| R3 | P0 | Script edits are lost when leaving the editor quickly | Verified | M |
| R4 | P1 | A failed script push is never retried by itself | Confirmed by reading | M |
| R5 | P1 | Deleting or re-importing a recorded line blocks script sync for good | Verified | M |
| R6 | P1 | After sign-in, data is still saved under the previous account | Verified | S |
| R7 | P1 | Web editor cannot save, create, invite or join; "Recording deleted" is false | Verified (SQL); delete toast by reading | M |
| R8 | P1 | A person can hold only one part per production | Verified | M |
| R9 | P1 | A production created signed out can never be shared | Confirmed by reading | M |
| R10 | P1 | Recordings are stored by absolute path and are skipped silently when it changes | Verified for a stale path | M |
| R11 | P1 | "Save Your Performance" replaces existing takes without saying so | Confirmed by reading | S |
| R12 | P2 | Re-recording in the studio writes over the only copy | Confirmed by reading | S |
| R13 | P2 | Studio can file a take under the wrong line if the script refreshes | Confirmed by reading | S |
| R14 | P2 | A second device can overwrite newer script edits | Verified | M |
| R15 | P2 | Re-recording during an upload can leave the old take in the cloud | Verified | S |
| R16 | P2 | Pressing Next during "Preparing voices" plays the skipped line over the next | Confirmed by reading | S |
| R17 | P2 | The previous line's match score carries into the next line on iOS | Confirmed by reading | S |
| R18 | P2 | Upload queue gives up after about a minute and is not tied to an account | Confirmed by reading | M |
| R19 | P2 | Deleted takes can come back, or stay on castmates' phones | Confirmed by reading | M |
| R20 | P2 | Accents, curly quotes, `#` and `?` in character names break uploads | Confirmed by reading against upstream storage code | S |
| R21 | P2 | Splitting or dragging lines at a scene edge corrupts scene ranges | Verified | S |
| R22 | P2 | Joining a production with no script leaves the previous script on screen | Confirmed by reading | S |
| R23 | P2 | Single invitations have no retry, and a retry after a claim fails forever | Verified (SQL); app side by reading | S |
| R24 | P2 | Deleting then re-downloading the iOS voice model leaves the robot voice until relaunch | Confirmed by reading | S |
| R25 | P2 | Nothing stops a broken build from shipping; no CI, no pinned Flutter | Verified | M |
| R26 | P3 | A finished scene can be recorded twice in history | Confirmed by reading | S |
| R27 | P3 | Android does not pause a rehearsal for a phone call | Confirmed by reading | M |
| R28 | P3 | Two failure detectors never fire (slow Supabase start, voice isolate death) | First by reading; second verified | S |
| R29 | P3 | Small data-consistency gaps in the editor and local save | Confirmed by reading | S |

---

## P0: data loss in ordinary use

### R1. Scripts over 1,000 lines are truncated, then the tail is deleted from the cloud

**What the user sees.** The organizer signs in on a new phone. The production opens and looks fine, but the last scenes are missing. They fix one typo. The missing lines are now gone from the cloud as well, so every castmate loses them on the next refresh. Castmates who join any script this long also get a shortened copy. *A Wrinkle in Time*, the project's own test import, has 1,130 to 1,140 dialogue lines before stage directions, so this is a normal-sized play.

**Cause.** PostgREST returns at most `max_rows` rows per request (`supabase/config.toml:18`, value 1000) and does not report an error when it cuts the result. The app never pages:

- `fetchScriptLines`, `lib/data/services/supabase_service.dart:804`
- `fetchRecordings`, `:612`
- `fetchRecordingProgress`, `:468`
- `fetchScriptScenes`, `:816` (unlikely to reach the limit)

The short copy is then saved locally by `_reconcileCloudScript` (`lib/features/home/home_screen.dart:358-381`), the join flow (`lib/features/join/join_production_screen.dart:556-573`), and hub sync (`lib/features/production_hub/production_hub_screen.dart:869-927`). The only guard refuses a copy less than *half* the local length (`home_screen.dart:426-428`), so 1,000 of 1,140 passes. The next edit calls `replace_script`, which removes every line not in the payload.

The scene ranges give no protection either. When a range runs past the truncated list, `buildParsedScriptWithCloudScenes` quietly falls back to derived scenes (`lib/providers/production_providers.dart:1266`).

**Evidence.** `zz_rel_row_cap_test.dart` runs the real `SupabaseService` against a real PostgREST 12 with the same limit and all migrations applied. It pushed 1,400 lines and fetched 1,000. Saving that copy back left 1,000 in the cloud, so 400 were deleted. If any removed line has a recording, the push fails with R5's error instead of deleting.

**Limit.** I did not contact the live project. 1,000 is also the hosted default. Check it under Project Settings > API > Max rows.

**Fix.** Page the reads, then check the total against a count the server already stores (`productions.script_line_count`, migration `20260830120000` line 908).

```dart
static const _pageSize = 500;

Future<List<Map<String, dynamic>>> _fetchAll(
  PostgrestTransformBuilder<PostgrestList> Function(int from, int to) page,
) async {
  final rows = <Map<String, dynamic>>[];
  while (true) {
    final batch = await page(rows.length, rows.length + _pageSize - 1);
    rows.addAll(batch);
    if (batch.length < _pageSize) return rows;
  }
}

Future<List<Map<String, dynamic>>> fetchScriptLines(String id) async {
  final before = await _scriptHead(id);            // revision + line count
  final rows = await _fetchAll((from, to) => _client
      .from('script_lines').select().eq('production_id', id)
      .order('order_index').range(from, to));
  final after = await _scriptHead(id);
  if (before.revision != after.revision || rows.length != after.lineCount) {
    throw IncompleteScriptException(got: rows.length, want: after.lineCount);
  }
  return rows;
}
```

- Recordings need a stable unique order for paging, for example `.order('line_id').order('user_id')`.
- `script_line_count` defaults to 0. Productions last pushed before that migration may hold 0 with real lines, so treat a null `script_revision` as "count unknown" and skip the check.
- Raising `max_rows` in the dashboard is a useful same-day stopgap, because it also protects builds already installed. It only moves the limit, so page as well.

**Test.** Keep the row-cap test in an integration suite. Add a unit test with a fake client that returns 1,000 rows at a time and assert that 1,400 come back.

### R2. iOS recorder stays open after leaving, jumping or pausing on your own line

**What the user sees.** Three versions of one bug:

- **Close the rehearsal while it is your line.** From then on, rehearsals show "Couldn't record your line — check microphone access" and capture nothing until the app is relaunched. Microphone access is fine.
- **Jump back or restart mid-line.** The next line's speech is saved as the earlier line's recording, and the next line is not saved. If the actor accepts "Save Your Performance", the cast hears the wrong words.
- **Pause and resume on your own line.** The take includes the false start and everything said in between.

If the input format changes while the recorder is open (AirPods connected, for example), listening itself fails with `RECORDING_BUSY` and line matching stops working.

**Cause.** The iOS capture pipeline refuses to start while a file is open (`ios/Runner/AppleSttPlugin.swift:197`, reported as `ALREADY_RECORDING` at `:813-821`), and refuses a new format (`:174`, `:613-623`). Only `stopRecording` (`:842`) closes the file. `stopListening` (`:769`) and `stopCurrentSession` (`:1198`) do not.

Several paths in `lib/features/rehearsal/rehearsal_screen.dart` only call `_stt.stop()`: `dispose` (`:682`), the close button (`:996`), "Choose Another Scene" (`:1688`), `_jumpBack` (`:3031`), `_restartScene` (`:3058`) and `_togglePause` (`:3130`). `_startCaptureForLine` also returns without stopping if the line changed while the native start was in flight (`:3434`). `_advanceLine` (`:2985`) and `_pauseForInterruption` (`:3103`) do it correctly.

This arrived with the capture rewrite in `7a4a265` (2026-08-30). Before that, a new recording simply replaced the open file. Android is not affected, because its `stop` releases the recorder.

**Evidence.** `zz_rel_capture_leak_test.dart` runs the real screen, `SttService` and `SttChannel` against a fake plugin that follows the Swift rules above. After closing on your own line, the next `startRecording` was refused and the microphone toast appeared. After jumping back, line 1's saved take contained line 2's words, and line 2 had none. The Swift itself was read, not run.

**Fix.** Close the capture on every exit, in both layers.

Dart, one helper used by all the paths above:

```dart
/// Ends any open capture without keeping it.
void _abandonCapture() {
  if (!_isCapturingAudio) return;
  _isCapturingAudio = false;
  unawaited(_stt.stopRecording().then((r) async {
    final path = r?['path'] as String?;
    if (path != null) await File(path).delete().catchError((_) => File(path));
  }));
}
```

Call it before `_stt.stop()`. In `_startCaptureForLine`, if the generation changed and `ok` is true, call `await _stt.stopRecording()` before returning.

There is one ordering risk. Finalizing is asynchronous and writes to `rehearsal_<lineId>.m4a`, so a late delete could remove a new take of the *same* line. Give each capture a unique file name, which also removes that risk from the existing code.

Swift, as the safety net: make the public `stop` call discard any open capture, and let `startRecording` discard a leftover one instead of refusing.

```swift
private func stopListening(result: @escaping FlutterResult) {
    stopCurrentSession()
    discardOpenCapture()   // finish pipeline, delete CAF, clear recordingPath
    result(nil)
}
```

Do not put this in `stopCurrentSession`. That also runs when the recognizer restarts itself mid-line, and the capture is meant to continue across it. Also check the order in `_confirmLineMatch`, which calls `_stopCaptureForLine` and then `_stt.stop()` without waiting (`:2893-2894`). The `finish` call must already have reached native code, which holds today because channel calls are ordered.

**Test.** Turn the two repro cases into regression tests and add pause/resume. On a device: close on your line, reopen, speak, and confirm the save prompt appears at the end.

### R3. Script edits are lost when leaving the editor quickly

**What the user sees.** Change a line, tap Back straight away, and the edit looks saved because the in-memory copy still shows it. After a relaunch, or after opening another production, the old text is back. If the user leaves a moment later, the edit is saved on the phone but never reaches the cast. No message appears in either case.

**Cause.** `scheduleScriptSave` (`lib/providers/production_providers.dart:836`) starts an 800 ms timer that uses the *screen's* `WidgetRef`. Once the screen is gone, `ref.read` throws and the save is dropped with only a log entry (`:848-853`). The comment there says editor screens flush on dispose, but `flushScriptSave` (`:859`) has no callers, and `ScriptEditorScreen.dispose` (`lib/features/script_editor/script_editor_screen.dart:66`) does not save.

The same dead `ref` affects three more cases:

- The cloud push runs after the local save has been awaited (`:793`, `:805`), so leaving in between drops the push.
- A save queued behind another reuses the old screen's `ref` (`:901-903`).
- A delayed save reads "the current production" when it runs, not the one that was edited.

`_reorderLines` (`script_editor_screen.dart:711`) and "Sync to cloud" (`:200`) call `persistScript` directly, so they can also overlap an autosave.

**Evidence.** In `zz_rel_data_test.dart`, an edit followed by leaving inside the window left the database at "before".

**Fix.** Move saving out of the widgets, and take the snapshot when the edit is made.

```dart
final scriptSaverProvider = Provider<ScriptSaver>((ref) => ScriptSaver(ref));

class ScriptSaver {
  ScriptSaver(this._ref);
  final Ref _ref;                            // lives as long as the app
  final _pending = <String, ParsedScript>{}; // productionId -> latest
  Timer? _timer;
  Future<void> _chain = Future.value();

  void schedule(Production p, ParsedScript s) {
    _pending[p.id] = s;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 800), flush);
  }

  Future<void> flush() {
    _timer?.cancel();
    final batch = Map.of(_pending);
    _pending.clear();
    return _chain = _chain.then((_) async {
      for (final e in batch.entries) {
        await _persist(e.key, e.value);
      }
    });
  }
}
```

- Send every save through it, including reorder, import and manual sync.
- Call `flush()` when the app is paused and before switching production.
- `teardownAccountState` (`:1539`) currently cancels the timer on sign-out, which discards a pending edit. It should flush first.
- `_persist` must catch its own errors, or one failure will stop the chain.

Calling `flushScriptSave(ref)` from `dispose` looks like a smaller fix but does not work, because `ref` cannot be used there.

**Test.** The repro test, plus: edit A then open B within 800 ms and check both; leave during a slow local save and assert that the push happens.

---

## P1: serious and likely to be hit

### R4. A failed script push is never retried by itself

**What the user sees.** The director edits the script on the theatre's poor Wi-Fi. The toast says the edits "are saved on this device and will retry on the next save". If they make no more edits, the cast never gets them. After an *import* there is no toast at all.

**Cause.** The retry in `_runScriptSave` (`lib/providers/production_providers.dart:873-882`) is only the message. Nothing records that a push is owed. `_acceptScript` (`lib/features/script_import/script_import_screen.dart:718`) ignores the result of `persistScript`, and so does reorder. When a production was created offline, its creation is retried from a durable queue, but its script is not pushed when that finally succeeds. The first push failed because the production did not exist yet.

**Fix.** Store a durable marker and drain it.

- Add a Drift table `script_push_outbox(production_id primary key, account, dirty_since)`. Write it in the same transaction as the local save and delete it after a confirmed push.
- Drain it at start, on reconnect, after a production is created in the cloud, and with backoff. This matches the production and bulk-invite queues already in the app.
- Read the script from Drift when draining, so the queue holds no copy.
- Until then, show the result in `_acceptScript`.

**Risk.** Automatic retries make R14 more likely, so ship the revision check with it.

**Test.** Fail the push once, restore connectivity, and assert that one push happens with the latest text. Repeat across a restart.

### R5. Deleting or re-importing a recorded line blocks script sync for good

**What the user sees.** The director cuts a line that someone has already recorded. Every push from then on fails with "Couldn't sync script changes to the cast", including unrelated edits. Re-importing a corrected PDF after anyone has recorded has the same effect.

**Cause.** `replace_script` rejects the whole payload if any recorded line is missing from it: `Recorded script lines cannot be removed` (`supabase/migrations/20260830120000_atomic_script_and_data_integrity.sql:1009-1022`). The app has no handling for this error, so the user cannot tell which line is at fault. A re-import creates new ids for every line, so *all* recorded lines count as removed. The guard is reasonable protection, but it has no way out.

**Evidence.** Reproduced in `backend_invariants.sql`.

**Fix.**

1. Return the blocking lines: `raise exception ... using errcode = 'P0001', detail = <json list of ids>`.
2. In the app, show "3 lines you removed have recordings from Ann and Raj", with Restore lines and Remove lines and recordings.
3. Add `p_remove_recorded uuid[] default '{}'`. The function deletes those recordings and queues their audio through the existing `recording_object_cleanup` table. The caller must name the ids, so a truncated push (R1) still cannot delete recordings.
4. On re-import, match new lines to old ones by character and normalized text, and keep the old ids. The app already has `diffScriptLines`, which is a good base.

**Risk.** Adding a parameter creates a second overload. Drop the old signature in the same migration, or PostgREST will report the call as ambiguous. Installed builds send only the existing named arguments, so the default covers them.

### R6. After sign-in, data is still saved under the previous account

**What the user sees.**

- Someone tries the app as a guest, signs in, and adds a production. Their guest production disappears from Home.
- On a shared iPad, actor A signs out and B signs in without restarting the app. B can see A's productions, and B's new production is saved into A's account. After a restart it is missing for B.

**Cause.** `productionRepositoryProvider` rebuilds correctly when the account changes (`lib/providers/production_providers.dart:93-97`). The notifiers that use it take it with `ref.read` and keep the first instance for the life of the app: `:108`, `:116`, `:372`, `:452`, `:465` and `:473`. `teardownAccountState` (`:1522`) clears their lists but does not replace the repository.

**Evidence.** Two tests in `zz_rel_data_test.dart`. After guest use, sign-in and an add, Home showed only the new production. After A then B, B's Home listed `A-private-play` and `B-play`, both stored under A, and B's own account had none.

**Fix.** Use `ref.watch(productionRepositoryProvider)` in those six places, so the notifiers rebuild with the account.

**Risks.**

- Rebuilding resets state, so anything holding an old notifier across the switch will fail with "used after dispose". `teardownAccountState` reads its notifiers up front, so move the namespace change to the end of it.
- `PendingCastInvitationNotifier` and `ProductionCloudCreationNotifier` hold connectivity listeners. Both must cancel them in `dispose`.
- Sign-in must reload the list after `claimLegacyProductions` finishes (`:89`), or claimed guest productions will not appear.

There is a related privacy point. `claimLegacyProductions` gives *all* guest productions to whoever signs in first (`lib/data/database/app_database.dart:649-666`). On a shared device that may be the wrong person. Asking "Keep the 2 productions made on this device?" would settle it.

### R7. Web editor cannot save, create, invite or join

**What the user sees.** The app offers "Edit on web" in the script editor, on Home and in Settings. The director edits for an hour in the browser and every save fails with a row-level-security message. Their edits exist only in that tab. New productions made there have no membership row, so they never appear in the phone app. Deleting a recording says "Recording deleted" but the cast can still hear it.

**Cause.** `web-editor/index.html` was last changed on 2026-08-13 (`45f24ae`). The migration of 2026-08-30 moved all writes to server functions.

| Web action | Location | Result on the current schema |
|---|---|---|
| Save script | `:2296-2318` | Delete affects 0 rows with no error, then the insert is refused |
| Create production | `:1969-1981` | Production created, membership refused, and the error is ignored |
| Invite | `:2820` | Refused |
| Join | `:2214`, `:2218` | Those function signatures no longer exist |
| Delete recording | `:3757-3787` | No delete policy, so 0 rows and no error. It then removes an old-style storage path and reports success |

Two problems will appear as soon as saving works again. The save drops `multi_characters`, so shared lines lose their speakers. The load at `:2002` and `:2336` is not paged, so R1 applies here too. U3 in the usability review describes a third: a save that fires while switching productions pairs one production's id with another's lines.

**Evidence.** Every row except the recording toast was reproduced in SQL. The toast follows from the missing delete policy and the code.

**Fix.** Today, hide the save and create buttons in the web editor, or remove the app links, so no one loses an hour of work. Then change it to call `replace_script`, `create_production`, `create_cast_invitation`, `join_production` and `claim_cast_invitation` (both with the join code), and `delete_recording_metadata`. That last one deletes only the caller's own takes, so if directors should be able to remove a castmate's take, it needs an organizer version. Treat a delete that affects no rows as a failure. Load in pages, and carry `multi_characters` and scenes.

**Test.** Run these calls in the SQL script used here as part of CI, so a migration cannot break the web editor unnoticed again.

### R8. A person can hold only one part per production

**What the user sees.** Doubling is normal in small casts. The director invites Ann as Hamlet and as the Ghost. She accepts Hamlet, and the Ghost invitation then fails with a database error. If she joins by code as the Ghost instead, the app says it worked, but she is still only Hamlet. A director who also acts cannot claim a part at all, because the organizer row already uses the slot.

**Cause.** The unique index on `(production_id, user_id)` (migration `20260830120000`, `:138`). `claim_cast_invitation` hits it at `:787`. `join_production` uses `on conflict … do nothing` and returns the existing row without mentioning that the requested character was ignored (`:737-748`). The same migration also deletes duplicate rows (`:132-136`), so people who already had two parts may have lost one when it ran.

**Evidence.** All three cases reproduced.

**Fix.** Two options:

- **Allow several rows per person.** Make the index `(production_id, user_id, character_name)`, and make `join_production` insert a row for each part. Before that, check every query that assumes one row per member (role checks, leave, restore, activity). Role checks should use "any row is organizer".
- **Keep one row and add `characters text[]`.** This is safer for access checks but needs changes on every screen that reads `character_name`.

I prefer the first, because invitations are already one row per part. Until then, make both functions return a clear "you already have a part in this production" result.

### R9. A production created signed out can never be shared

**What the user sees.** Someone tries the app without an account, imports a script and assigns parts. They like it and sign in to invite the cast. The production has a join code, but nobody can join with it.

**Cause.** Signed-out productions get `organizerId: 'local'` (`lib/features/home/home_screen.dart:791`). On sign-in, `claimLegacyProductions` changes only `account_namespace` (`lib/data/database/app_database.dart:649-666`). It does not change `organizer_id` or add a cloud-create row. `persistScript` then skips the push because the organizer does not match (`lib/providers/production_providers.dart:796`), and the cast screens hide or skip cloud actions for `'local'` (`cast_manager_screen.dart:105`, `:310`). Nothing ever creates the production on the server.

**Fix.** After sign-in, offer "Share this production with a cast?". On yes, in one local transaction, set `organizer_id` to the user, add the existing cloud-create outbox row, and add the script push marker from R4. The outbox then does the rest. Do not upload automatically, because imported scripts may be licensed. Leave out the bundled demo, which also uses `'local'` (`demo_production_service.dart:70`).

### R10. Recordings are stored by absolute path and skipped silently when it changes

**What the user sees.** The app updates, and iOS gives it a new container path. Any take not yet uploaded is never uploaded, with no message. The actor's own takes and castmates' cached takes play as the computer voice in rehearsal, although the Recordings screen still plays them.

**Cause.** `localPath` is saved as an absolute path (`lib/data/repositories/production_repository.dart:341`). The rest of the app checks only whether that exact path exists:

- The background sync skips it without counting or logging (`lib/data/services/recording_sync_service.dart:386`).
- The upload queue drops the job (`lib/data/services/sync_queue.dart:564`, `:701`).
- The offline cache drops the entry (`recording_sync_service.dart:180`).
- Rehearsal plays the stored path directly (`rehearsal_screen.dart:2317`, `:2345`).

Only the recordings browser has a fallback (`lib/features/recording_studio/recordings_browser_screen.dart:640-667`), and its comment describes this same path change. So does the script editor's PDF lookup.

**Evidence.** A take with a stale path but a real file in `Documents/recordings` was never uploaded and nothing was reported. I could not observe an iOS update here. That part rests on Apple's documented behaviour and the app's own comments.

**Fix.** Resolve in one place, at load time.

```dart
/// Stored paths may be absolute from an older container.
String resolveRecordingPath(String stored, String docsPath) {
  if (File(stored).existsSync()) return stored;
  return p.join(docsPath, 'recordings', p.basename(stored));
}
```

Use it in `_recordingFromRow`, when the queue is loaded, and in the cache manifest reader (with the cache directory). Store only the file name for new rows. When a take still cannot be found, count it and show it ("2 takes are missing from this device") instead of `continue`.

**Test.** The repro test, plus a queue job and a cache entry with an old container prefix.

### R11. "Save Your Performance" replaces existing takes without saying so

**What the user sees.** An actor records polished takes in the studio. Later they run a scene, and at the end the app offers to save the performance. They accept, and every studio take for lines in that scene is replaced by whatever the phone heard while they stumbled through, for the whole cast. There is no undo.

**Cause.** `_saveRehearsalCaptures` copies each capture over `recordings/<lineId>.m4a` and queues the upload (`rehearsal_screen.dart:3590-3624`). The dialog (`:3541-3546`) says lines will be saved and does not mention replacement.

Two smaller problems are in the same loop:

- The temporary file is deleted before the new take is registered (`:3600`), and `ref.read` runs after awaits (`:3610`). Leaving during the save throws for each remaining take, and the captures are then cleared.
- `add(recording)` is not awaited, so a failed database write is still counted as saved.

**Fix.** Count lines that already have a take and offer a choice, with the safe one as the default: **Save 12 new lines** / **Replace all 20, including 8 you already recorded** / **Discard**. Read the notifier before the first `await`. Write to a new file name for each take, `await` the row, and only then delete the temporary file and the old take.

---

## P2: real, but narrower

### R12. Re-recording in the studio writes over the only copy

`_startRecording` records straight into `recordings/<lineId>.m4a` (`lib/features/recording_studio/recording_studio_screen.dart:661-673`), which is the file the existing take uses. If the app is killed, crashes, or fails to start properly during a re-record, the good take is destroyed. An upload in progress can also read the half-written file.

The rehearsal capture on iOS already solves this with a temporary file and an atomic rename.

**Fix.** Record to `recordings/.<lineId>.<uuid>.part.m4a`. After a successful stop, check that the file is not empty and rename it to `<lineId>-<uuid>.m4a`. Save the row, then delete the old file. Remove stale `.part` files at start. The unique name also closes the upload overlap, and R15 needs the same change. **Test:** fail the recorder after start and assert that the old take still plays.

### R13. Studio can file a take under the wrong line if the script refreshes

The line is worked out from an index when recording *stops* (`recording_studio_screen.dart:715`, and `:134` on dispose), not when it starts. `build` recomputes `_myLines` whenever the script changes (`:289-292`). If a background refresh brings in a script with one line added earlier while the actor is recording, the audio is registered under a different line. If the list got shorter, `_myLines[_currentLineIdx]` at `:307` throws a `RangeError` and the screen shows an error.

**Fix.** Set `_recordingLine = line` in `_startRecording` and use it in both stop paths. When `_myLines` changes, find the current line again by id and clamp the index. Postpone the change while recording. **Test:** pump the studio, start, replace the script with one that has an extra earlier line, stop, and check the registered id.

### R14. A second device can overwrite newer script edits

`replace_script` accepts any payload from the organizer. The server already creates a `script_revision` for each push, but the app does not send back the revision it started from. The organizer's own device also never pulls newer text by itself (`home_screen.dart:413`). An iPad that was last opened a week ago will, on its next edit, undo a week of changes made on the phone.

**Evidence.** In SQL, device A fixed a typo and device B pushed its old copy. A's fix was gone and both calls reported success.

**Fix.** Keep the last seen revision locally and send it as `p_base_revision uuid default null`. If it is given and differs, raise a distinct error. The app then fetches and shows the existing difference dialog. A null value keeps installed builds working. Also check for a newer revision when the organizer opens a production.

### R15. Re-recording during an upload can leave the old take in the cloud

An actor opens a production, background sync starts uploading take 1, and they record take 2. When take 1 finishes, `onLocalUploaded` stamps its URL on the line without checking which take it belongs to (`lib/providers/production_providers.dart:1023-1027`). Take 2 now looks uploaded. The queue path does pass the take's id (`:990`), so this affects only the background path.

The server has no protection either. `save_recording_metadata` lets an older `recorded_at` replace a newer one (migration `20260830120000`, `:368-378`).

**Evidence.** Both halves reproduced, in Dart and in SQL.

**Fix.** Pass the recording's id through `onLocalUploaded` into `markUploaded(expectedRecordingId:)`. On the server, add `where excluded.recorded_at >= recordings.recorded_at` to the upsert. When nothing was updated, queue the *new* object for cleanup and return `{"saved": false}`. Device clocks can be wrong, so reject times more than a few minutes in the future, or one bad clock would block all later takes.

### R16. Pressing Next during "Preparing voices" plays the skipped line over the next

`_playOtherLine` waits for voices to load, for up to about 30 seconds. It then checks only that the screen is still in the `playingOther` state (`rehearsal_screen.dart:2289-2293`). If the user pressed Next and the next line is also another character's, that is true again. The old call continues, and two lines compete for the player. When the first one ends, it advances the wrong line. The recording branch has the same gap: skipping during `setFilePath` throws, and the handler at `:2325` falls through to speaking the old line with the computer voice.

**Fix.** Use the check the microphone side already uses:

```dart
final generation = _lineGeneration;
await _preRollVoices(line);
if (!_isCurrentLineSession(generation)) return;
```

Repeat it after every `await` in this method and at the top of both `catch` blocks. **Test:** hold the pre-roll with a completer, press Next, release it, and assert that `speak` was called once.

### R17. The previous line's match score carries into the next line on iOS

`_matchScore` is set when speech is recognized (`rehearsal_screen.dart:2696`) and never cleared when a new line starts on iOS. Android clears it. After a well-matched line, the next line begins with a passing score. A cough followed by silence can then confirm the new line without it being spoken (`:2613-2615`). Skipping it, or letting it time out, records it as completed (`:1850`, `:2970`). Practice statistics come out better than the rehearsal was.

**Fix.** In `_startListeningForMyLine` (`:2496`), before the first `await`, set `_matchScore.value = 0` and `_recognizedText.value = ''`. **Test:** match line 1, press Skip on line 2 without speech, and assert that it is recorded as skipped.

### R18. Upload queue gives up quickly and is not tied to an account

Three gaps in `lib/data/services/sync_queue.dart`:

- **It gives up.** A job gets five attempts, with 4, 8, 16 and 32 seconds between them (`:653-666`), about a minute plus the time each attempt takes. After that it stays failed. When the network returns, `start()`'s listener processes only pending jobs (`:433-443`), and `_scheduleUploadRetry` leaves out jobs with five attempts. The toast tells the actor to re-record the line (`production_providers.dart:1000`), which is not necessary. Opening the production again usually recovers it through background sync, so this is a delay more than a loss.
- **It uses whoever is signed in.** Jobs hold no user id, and `saveMetadata` uses the current user (`:139`). After an account switch, A's take is uploaded as B's, or is refused and used up.
- **It does not restart.** Signing out calls `stop()` (`:460-464`), and `start()` is called only in `main.dart:64`. After signing back in, there is no reconnect listener until relaunch.

**Fix.** Return failed jobs to pending, with the count reset, on reconnect and on sign-in. Give up only on errors that retrying cannot fix (a missing file, or a permission or validation error). Add `userId` to the job, process only matching jobs, and call `start()` after sign-in. For jobs already on devices, assign the owner of the production's namespace. Change the toast to "will upload when you're back online".

### R19. Deleted takes can come back, or stay on castmates' phones

In `recordings_browser_screen.dart:505-615`:

- Deleting does not cancel a queued or running upload of that take. If the upload finishes afterwards, the recording is in the cloud again. For a take not yet uploaded, the screen reports a clean "Recording deleted" (`:600`).
- If the cloud delete fails, the user is told, but the local row that held the information is already gone, so it cannot be retried.
- Castmates who had already downloaded the take keep hearing it. The live channel listens only for inserts and updates (`supabase_service.dart:873`, `:886`), and `syncForProduction` never removes cached takes that are missing from the cloud list.

**Fix.** Add `SyncQueue.cancel(productionId, lineId)` and call it first. The queue already discards an upload whose job disappeared. Record cloud deletes in a small outbox. In `syncForProduction`, after a *complete* fetch, remove cached takes for that production that the server no longer lists. Do this only after R1's paging is in place, because pruning against a truncated list would delete good takes.

### R20. Some character names break uploads

The storage key includes the character's name with only `/` replaced (`supabase_service.dart:519`, `:553`). Supabase storage accepts ASCII letters, digits and a short list of symbols in keys. It rejects accents, curly quotes and `#`. A part called `ÉMILE` or `O’BRIEN` (Word and many PDFs produce the curly form) can never upload. After about a minute the actor is told to check their connection. A name containing `?` is cut at the `?` when the URL is turned back into a key (`:600-608`), so the wrong object is deleted later.

I checked the rule in the current open-source storage server. I did not upload to the live project.

**Fix.** Leave the name out of the key, since `lineId` already identifies the line: `$productionId/lines/$lineId/$unique.m4a`. The storage policies stay valid, because `recording_object_production()` uses only the first path segment (`20260703140000_security_lockdown.sql:37-46`). Existing files keep working because the full URL is stored. **Test:** a table of names including `ÉMILE`, `O’BRIEN`, `GUARD #2` and `WHO?`.

### R21. Splitting or dragging lines at a scene edge corrupts scene ranges

`ParsedScript.remapScenes` (`lib/data/models/script_models.dart:331-355`) finds each scene's new range from the lowest and highest positions of its *old* lines.

- Split the last line of a scene, and the second half has a new id. It falls outside the scene and is not rehearsed.
- Drag a line from Scene 1 into Scene 3, and Scene 1 now stretches to include all of Scene 2.

**Evidence.** Both reproduced: a range end of 1 instead of 2, and 3 instead of 0.

**Fix.** Assign each line to a scene, then compute ranges from that. A new line takes the scene of the line before it. A moved line takes the scene of its new neighbours. For the split, `_applySplit` can simply extend the containing scene. After any edit, check in debug builds that ranges are ordered, do not overlap and cover every line.

### R22. Joining a production with no script leaves the previous script on screen

If the director has not imported a script, or the download fails, the join flow sets the new production but does not clear `currentScriptProvider` (`join_production_screen.dart:575-581`). The hub then shows the *previous* production's script under the new title. An edit made there saves the old play's lines under the new production id. The line ids are the same, so this can move the rows away from the original production in the local database.

**Fix.** Set `currentScriptProvider` to null in that branch, and tell the two cases apart: "The director hasn't added a script yet" or "Couldn't load the script, try again". In general, changing `currentProductionProvider` should clear the script in one place, not in each screen.

### R23. Single invitations have no retry

Bulk cast setup uses a durable queue. The single-invite dialog (`cast_manager_screen.dart:892-934`) calls the server directly and, if that fails, asks the director to "tap the share icon" later. Nothing remembers that the invitation is missing from the server.

A second problem affects both routes. If the invitation reached the server, the reply was lost, and the actor claimed it before the retry, `create_cast_invitation` raises `Invitation id is already in use with different values` (migration `20260830120000`, `:831-838`), because it requires `user_id` to be null. The retry then fails for good.

**Evidence.** The second problem was reproduced in SQL.

**Fix.** Send the single invite through the same queue. In the function, treat a matching row that already has a `user_id` as success and return it.

### R24. Deleting then re-downloading the iOS voice model leaves the robot voice until relaunch

`unloadKokoro` clears `_kokoroLoaded` only in its `catch` block (`lib/data/services/tts_service.dart:1204-1214`). On success the flag stays true although the native engine is gone. After a new download, `tryLoadKokoro` sees the flag and returns at once (`:142`), so the engine is never loaded. Every line fails natively and falls back to the system voice, while the AI Models screen shows the voice as ready.

Android escapes by accident: it has no `unloadModel` method, so the call throws and the `catch` clears the flag. Its model isolate is never stopped, though, and keeps its memory.

**Fix.** Move the three assignments to a `finally` block, and call `KokoroOnnxService.instance.stop()` on Android. **Test:** mock the channel, unload, and assert that `isKokoroLoaded` is false and a later load calls `loadModel`.

### R25. Nothing stops a broken build from shipping

**Release scripts run no checks.** `scripts/ship-testflight.sh`, `ship-play.sh`, `play-preflight.sh` and `deploy.sh` do not run the tests or the analyzer, and there is no CI configuration in the repo. `HANDOFF.md:92-93` lists `flutter test` and `flutter analyze` as manual steps, and `docs/RELEASING.md` does not mention them. `ship-testflight.sh` also does not check for uncommitted changes, so a shipped build may not match any commit. `HANDOFF.md` records builds 162 and 163 failing to compile after a merge, which CI on macOS would have caught. No automated check covers the iOS recorder either, which is how R2 got through.

**The baseline is not clean.** On Flutter 3.44.9 at this commit:

| Check | Result |
|---|---|
| `flutter test` | 698 passed, 3 skipped, 1 failed |
| `flutter analyze` | 134 issues: 0 errors, 5 warnings (`HANDOFF.md:93` says 0 warnings) |
| `scripts/tests/test_python_tools.py` | 5 of 6 fail |

- **The Flutter failure is a test-environment problem.** `test/database_startup_contention_test.dart`, "production database setup waits for a transient external lock", failed every time on Linux. `flutter test` runs the Dart profiler, which interrupts the process about every millisecond. That cuts short the sleep inside SQLite's built-in busy handler, so the 3-second timeout (`lib/data/database/app_database.dart:1217`) ends after about 40 ms. The same package outside `flutter test` waited 532 ms for a 500 ms lock and succeeded. This is not evidence that shipped builds are wrong, because release builds have no profiler. Debug and profile builds on Android may be affected, but that is untested. A Dart busy handler with its own sleep did wait correctly under `flutter test`. It would run Dart code on the database isolate, so changing only the test is the more cautious choice.
- **The Python failures come from the merge.** The tests were added in `7a4a265` along with `align_dialogue_blocks`. Merge `789b4f5` kept the tests but took `compare_macbeth_versions.py` from the other side (`4afaa94`), where that function does not exist. The Folger PDF error and the two `parse_script.py` failures look like the same mix, though I did not trace those. They are developer tools, not app code, but the merge may have dropped other work the same way.
- **The same merge committed a licensed script.** `HANDOFF.md` says `scripts/Wrinkle in Time by Sie.pdf` is licensed and must not be committed, but it is tracked in git as of `789b4f5`. The GitHub repository is public, so the script is downloadable now. Deleting the file hides it from the current tree only; removing it fully means rewriting history.

**The Flutter version is not pinned.** There is no `.fvmrc`, `.tool-versions` or similar, and `pubspec.lock` only says `>=3.44.0`. Tested on 3.47.3, a September 2026 release (stable is now 3.50.4, which I did not try):

- `flutter pub get --enforce-lockfile` fails, because six packages would change.
- Without that flag it resolves, but the app does not compile: `pdfrx_engine` 0.3.9 fails in `pdf_file_cache.dart:380`.
- `flutter pub upgrade pdfrx pdfrx_engine` moves them to 2.4.8 and 0.4.7, both allowed by `pubspec.yaml`. A small test that imports `pdfrx` then compiles and passes. I did not test PDF import on those versions.

**Fix.**

1. Pin the version now (`.fvmrc` with `3.44.9`, and `flutter: 3.44.9` under `environment` in `pubspec.yaml`), and state it in `docs/RELEASING.md`.
2. Add `scripts/check.sh` with `flutter pub get --enforce-lockfile`, `flutter analyze --no-fatal-infos`, `flutter test`, the Python tests, and the migration check included with this review. Call it at the top of both ship scripts, and stop if `git status --porcelain` is not empty before the version bump.
3. Run it in GitHub Actions on Linux for every push. Add a macOS job running `flutter build ios --release --no-codesign`, which would have caught builds 162 and 163.
4. Fix or remove the failing tests first, so the check starts green. A check that always fails gets ignored.

---

## P3: minor

### R26. A finished scene can be recorded twice in history

`_handleRemoteSkip` (`rehearsal_screen.dart:3206`) does not check the state. After the summary appears, pressing Next on headphones or the lock screen calls `_advanceLine`, which reaches `_completeScene` again (`:3003`). That saves another session (`:2070`). `_togglePause` can also move a completed scene into `paused`. **Fix:** return early from both when the state is `sceneComplete`, and make `_completeScene` do nothing if it has already run for this session.

### R27. Android does not pause a rehearsal for a phone call

The rehearsal screen pauses on `onAudioInterruption` and `onAudioRouteLost` (`rehearsal_screen.dart:325-329`). Only the iOS plugin sends them (`AppleSttPlugin.swift:431`, `:445`). No Android code does. During a call, the actor's lines pass on the silence timer and a computer-voice line can wait up to 60 seconds (`tts_service.dart:1001`). The recording may be silent. **Fix:** request audio focus in Kotlin and send the same two events on focus loss and on `ACTION_AUDIO_BECOMING_NOISY`. `audio_session`, already used by the app, offers both as streams, so this may need no Kotlin.

### R28. Two failure detectors never fire

- **Slow, then failed, Supabase start.** If start-up takes over 5 seconds and *then* fails, the error is logged but `initializationResult` is never completed (`supabase_service.dart:85-91`), although its own comment says it completes false on failure. `app.dart:231` waits for it forever, so that run has no sign-in listener. Add `_completeInitialization(false)` to that `catchError`. The auth listener at `app.dart:242` also has no `onError`.
- **Android voice isolate death.** `kokoro_onnx_service.dart` relies on the port's `onDone` to notice that the isolate died. A Dart `ReceivePort` does not close when the isolate at the other end dies, so that code never runs and waiting lines hang. `receiveport_ondone.dart` shows this: two seconds after the crash, `onDone=false` and `onExit=true`. Pass `onExit:` and `onError:` ports, as `live_asr_service.dart` already does. This is rare, because most errors are caught inside the isolate, and a native crash takes down the whole app instead.

### R29. Small data-consistency gaps

- After any edit, character line counts ignore shared lines (`script_editor_screen.dart:1381-1386`, `:1440-1445`). A character who speaks only in shared lines drops out of the list. Count `multiCharacters` as well.
- `persistScriptLocally` saves lines and scenes in two transactions (`production_providers.dart:918-919`). If the app is killed in between, scene ranges point into the wrong lines. Use one repository method with one transaction.

---

## What holds up well

- **Migrations.** All 22 applied cleanly in order to an empty Postgres 16. `replace_script` runs in one transaction and checks its whole payload before changing anything.
- **Audio clean-up.** Replaced audio goes through a durable server-side queue, and every take has a unique object name, so a failed upload cannot damage the previous one.
- **Queues that already work.** Production creation and bulk invitations survive restarts and retry with the same ids. They are the model for R4 and R19.
- **Upload queue persistence.** Changes are written to the database with generation numbers, and replacing a take during an upload is handled correctly there.
- **Model downloads.** Files are staged, checked by size and SHA-256, and swapped in with a rename. A bad download never replaces a working model, and iOS downloads resume in the background.
- **iOS capture finalizing.** Audio is written to a recovery file and only a validated result replaces the target. R2 is about not calling this, not about how it works.
- **Speech callbacks.** Late recognition results are dropped by a line-generation check. R16 is the one place that check is missing.
- **Deep links.** Join links are validated and cleaned, and a bad link gives a clear message.
- **Play release checks.** The Android script checks the signing fingerprint before uploading, and the TestFlight script refuses a stale archive.

## Suggested fix order

1. **Same day.** Raise `max_rows` on the server (R1 stopgap). Disable saving in the web editor or remove its links (R7). Pin Flutter 3.44.9 (R25).
2. **Next build.** R1 paging, R2, R3, R6, R17, R16, R24, and the warning in R11. Apart from R1 and R3 these are small changes, and they cover most of the silent loss.
3. **Following build, with one migration.** R4, R5, R14, R15 and R23 all touch script or recording writes, so they are best designed together. Ship R14's revision check with R4's automatic retry.
4. **Then.** R10 and R12 together, because both change how files are named. Then R13, R18, R19 (needs R1), R20, R21 and R22.
5. **Product decisions first.** R8 (doubling) and R9 (sharing a signed-out production) both need a choice about how it should work.
6. **Alongside.** Get the baseline green and add CI (R25), then the P3 items.

## Coverage and limits

**Tests used.** All in `repro-reliability/`, next to this file. The Dart tests assert the *correct* behaviour, so they fail today and should pass once fixed.

| File | Covers | How to run |
|---|---|---|
| `zz_rel_capture_leak_test.dart` | R2 | Copy to `test/`. Run one case at a time: `--plain-name closing`, `--plain-name "jump back"` |
| `zz_rel_data_test.dart` | R3, R6, R10, R15, R21 | Copy to `test/` and run normally |
| `zz_rel_row_cap_test.dart` | R1 | Needs a local PostgREST on port 3543 with `db-max-rows = 1000` and the test JWT secret from the file |
| `run_sql.sh`, `stub.sql`, `backend_invariants.sql` | R5, R7, R8, R14, R15, R23 | `run_sql.sh <repo root>` as a non-root user with Postgres 16. Starts and removes its own server |
| `receiveport_ondone.dart` | R28 | `dart run` |

**Read closely.** App start and account handling, providers, repository and database, Supabase service, both sync services, all migrations, rehearsal logic, recording studio and browser, TTS and speech services, the iOS and Android speech plugins, the iOS voice and download services, model download service, the two voice/recognition isolates, deep links, and the release scripts.

**Read in part.** Script editor, import, join, cast manager, Home, hub and settings screens (the save and sync paths); the web editor (network code only).

**Not reviewed.** Script parsing and OCR quality, voice cloning, demo content, the macOS plugins, the OCR and PDF native plugins, and Fastlane lanes. I did not judge the overall quality of the existing tests.

**Not possible here.**

- No Xcode or phone. All Swift and Kotlin conclusions come from reading, so confirm R2, R24 and R27 on devices.
- The live Supabase project was not contacted. Its actual row limit, applied migrations and settings are unchecked.
- The local database uses small stand-ins for Supabase's `auth` and `storage` schemas, so storage rules were tested only as far as the migrations define them.
- The full Flutter and Python suites, the analyzer and the profiler timing were run separately at the same commit. I include those results but did not repeat them.
- The network policy blocked only Flutter's own usage reporting, which did not affect any result.
