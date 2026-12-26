# Performance review — 2026-12-22 (build 168, commit 41143d0)

## Summary

The app is in good shape in the places performance reviews usually complain about: list rebuilds, database setup, isolates, image caching and startup order are all handled. The problems that remain are mostly in the hand-offs between components, and two of them undo work the app has already done.

- On iOS, the Kokoro audio prepared for the next line is deleted at every line change. In the test harness the next line then falls back to the system voice, or is synthesized a second time.
- On Android, no microphone level event reaches Dart. Silence detection never fires and the mic meter stays flat.

Fix these first:

1. **F1**: keep prefetched Kokoro audio across line changes (iOS). Patch included, about 20 lines.
2. **F2**: repair the Android mic level payload, and convert it from peak to RMS at the same time.
3. **F3**: start synthesizing upcoming lines while a castmate's recording plays.
4. **F4**: fix the quadratic check and the database-wide locks in `replace_script`. Prototype included; about 45 times faster on a 4,000-line recorded script.
5. **F5**: stop keeping the OCR models in memory for the life of the app.

"Measured" means I ran the code or a faithful harness on a Linux x86 machine. No iPhone or Android device was available, so nothing here is a device timing unless it says so.

## Findings

| ID | Severity | Title | Status | Effort |
|---|---|---|---|---|
| F1 | P1 | iOS: prefetched Kokoro audio is deleted at every line change | Measured (device fallback confirmed by reading) | S |
| F2 | P1 | Android: mic level events never reach Dart, so silence detection is dead | Measured | S |
| F3 | P2 | No synthesis runs ahead while a castmate's recording plays | Confirmed by reading | S |
| F4 | P2 | `replace_script` is quadratic and locks three tables for every production | Measured | M |
| F5 | P2 | OCR models load at every launch and are never released | Measured (x86) | S–M |
| F6 | P2 | Speech models are never unloaded, and nothing reacts to memory pressure | Confirmed by reading | M |
| F7 | P2 | One edited line rewrites and re-uploads the whole script | Measured | M |
| F8 | P2 | The source-page highlight runs OCR again on a page already read at import | Confirmed by reading | M |
| F9 | P2 | iOS: audio session and engine are rebuilt on the main thread every turn | Suspected | M |
| F10 | P2 | Android: 350 ms of silence is added before most cues that follow the actor | Confirmed by reading | M |
| F11 | P2 | iOS: a mid-line pause restarts recognition with a gap of at least 200 ms | Confirmed by reading | M |
| F12 | P3 | Player is stopped and reloaded between chunks of one line | Suspected | M |
| F13 | P3 | Android: recorder setup and a join of up to 1.5 s run on the main thread | Confirmed by reading | S |
| F14 | P3 | First recording sync saves its manifest only at the end; the cache has no size limit | Confirmed by reading | S |
| F15 | P3 | Each uploaded take costs at least four sequential round trips | Confirmed by reading | S–M |
| F16 | P3 | Web editor redraws every line on every click, with a quadratic colour lookup | Measured | S |
| F17 | P3 | About 2.6 MB of unused assets ship in the app | Measured | S |
| F18 | P3 | `script_lines` is published to realtime but nothing subscribes | Confirmed by reading | S |

---

### F1 (P1) — iOS: prefetched Kokoro audio is deleted at every line change

**What the user feels.** AI-voiced lines can come out in the robotic system voice, or start late, although their audio was ready. It can affect any Kokoro line that was prefetched before the previous line ended, which is the normal case during rehearsal and read-through on iPhone.

**Cause.**
- `_advanceLine` calls `_tts.stop(reason: 'advanceLine')` on every transition (`lib/features/rehearsal/rehearsal_screen.dart:2989`).
- `stop()` increments `_deliveryEpoch` and releases every tracked audio file (`lib/data/services/tts_service.dart:1163-1175`, `807-810`). That includes files prefetched for later lines. The native side deletes the file (`ios/Runner/KokoroMLXService.swift:471-491`).
- 100 ms later the next line picks up the now-dead paths from `_ttsPrefetch` (`rehearsal_screen.dart:2378`).
  - If the prefetch had finished, `setFilePath` on the missing file throws (`tts_service.dart:966`). The generic catch returns `false` (`1063-1069`) and the caller uses the system voice.
  - If it was still running, the result is discarded (`777-781`) and the chunk is synthesized again.
- `_prefetchLineAudio` will not queue the line again, because its key is still in the map (`rehearsal_screen.dart:2125`).

This arrived with commit 7a4a265 (2026-08-30). No existing test covers it. The Android ONNX path does not track ownership this way and is not affected.

**Measurement.** Real `TtsService`, with a fake native channel (400 ms synthesis) and a fake audio player that rejects missing files:

| Case | HEAD | With patch |
|---|---|---|
| Prefetch finished before the line change | Line B spoken by the **system voice** | Kokoro audio after 15 ms |
| Prefetch still running | Kokoro audio after 561 ms, 3 synthesis calls | 175 ms, 2 calls |

**Not proven on a device:** that the iOS player also rejects the missing file. On a real phone the repeat synthesis may also be quicker than shown if the native cache answers it.

**Fix.** Track prefetched files separately so `stop()` leaves them alone. They are still released after playback, or by `releasePreparedKokoro` when rehearsal closes (`rehearsal_screen.dart:636-639`).

```dart
final Set<String> _prefetchedMlxDeliveries = {};

// in _trackMlxDelivery(..., {bool callerOwned = false})
if (callerOwned) {
  _prefetchedMlxDeliveries.add(path);   // stop() must not reclaim it
  return path;
}
```

`prepareKokoro` passes `callerOwned: true`, and `_releaseSynthesizedPath` accepts either set. The full diff is `bench-performance/F1-prefetch-ownership.patch`. The existing `tts_service_test.dart` passes with it.

**Risk.** Files for lines the user skips stay on disk until rehearsal closes. For jumps (`_jumpBack`, scene change) you may want to release entries that are no longer within the lookahead.

**Confirm.** Add `kokoro_prefetch_delivery_test.dart` to the suite. On a phone, rehearse a scene with two AI characters and look for `Kokoro playback failed` in the debug log. It should disappear.

---

### F2 (P1) — Android: mic level events never reach Dart

**What the user feels.** The mic meter does not move. Without the Live Line Matching model, a line ends five seconds after listening starts, whether the actor finished in one second or is still speaking. With the model, the app cannot tell whether the actor is still talking when it decides to advance.

**Cause.** `AndroidSttPlugin.kt:416` (and `:168`) sends `onLevel` as a bare number. Since commit 4afaa94 (2026-09-06), Dart expects a map with `sessionId` and `level` (`lib/data/services/stt_channel.dart:212-216`), so the cast throws. The effects:

- `onLevel` and `onSilence` never fire (`rehearsal_screen.dart:3324-3356`).
- `inputLevel` stays 0. The check that waits for the actor to go quiet (`2826`) always sees silence, and the guard for an actor who is audibly mid-line (`2941`) never triggers.
- Only the fixed five-second `_silenceTimeout` remains (`132`, `2924-2979`).

The system-recognizer path has the same mismatch: `onDone` sends `null` (`:185, 205, 210`) and `onResult` has no `sessionId` (`:177, 184`).

**Measurement.** Ten level events sent through the real channel handler: **0 of 10** delivered with the Android payload, 10 of 10 with the iOS payload.

**Fix.** Two parts, and they belong together.

1. Send the same shape as iOS. Dart already passes `sessionId` to `startRecording` (`stt_channel.dart:240-253`).
2. Send RMS rather than peak. iOS sends RMS (`AppleSttPlugin.swift:662`) and the 0.02 threshold is documented as RMS (`stt_service.dart:101-102`), but Android computes the peak (`AndroidSttPlugin.kt:400-404`). Peak is always higher, so fixing only the payload could make ordinary room noise count as speech and stop lines from ending.

```kotlin
// startRecording
levelSessionId = call.argument<Int>("sessionId")

// captureLoop, replacing the peak calculation
var sum = 0.0
for (i in 0 until n) { val s = pcm[i] / 32768.0; sum += s * s }
val level = kotlin.math.sqrt(sum / n)

channel.invokeMethod("onLevel", mapOf("sessionId" to session, "level" to level))
```

Capture `session` as a local when the loop starts, so late events carry the old id.

**Expected gain.** With no model installed, a short line ends after the configured pause (500 ms by default) instead of five seconds, and long lines are no longer cut off.

**Risk.** Microphone gain varies between Android devices. Check 0.02 on the Fire tablet and one phone in a normal room.

**Confirm.** Keep `android_onlevel_test.dart` as a contract test. On a device, the meter should move and the log should show `line ended (matched)` more often than `silence timeout`.

---

### F3 (P2) — No synthesis runs ahead while a castmate's recording plays

**What the user feels.** After a run of recorded lines, the next AI-voiced line starts with a pause. It is worst on Android, where a comment in the code records silences of 6–10 seconds when prefetching started too late (`rehearsal_screen.dart:2395-2402`).

**Cause.** Prefetching starts from `_tts.onPlaybackStarted` (`:319`). The two recording branches play and return without triggering it (`:2312-2325`, `:2339-2353`). An earlier AI line covers the next two other-character lines, so the gap appears after two or more recordings in a row, or when a scene opens with recordings.

**Fix.** Call it before `play()` in both branches:

```dart
_prefetchUpcomingOtherLines();
await _player.play();
return;
```

The method is already safe to call repeatedly (`:2125`) and also warms loudness data for upcoming recordings (`:2119-2121`).

**Expected gain.** Synthesis overlaps the whole recording rather than starting after it. Do F1 first; otherwise iOS deletes the result.

**Confirm.** Rehearse recording, recording, AI line. `Kokoro prefetch ready` should be logged before the recording ends.

---

### F4 (P2) — `replace_script` is quadratic and locks three tables for every production

**What the user feels.** Saving a long script that has recordings is slow. While it runs, recording uploads and script saves in *other* productions wait. The function runs for every debounced organizer edit (F7).

**Cause** (`supabase/migrations/20260830120000_atomic_script_and_data_integrity.sql`):

- The "Recorded script lines cannot be removed" check (`1009-1022`) compares each recorded line against the JSON payload. Postgres plans it as a nested loop. With 4,000 lines that is 8 million comparisons and 5.0 of the 5.2 seconds.
- Every line is written twice, once to move its order out of the way (`1026-1032`) and once by the upsert (`1034-1061`), even when nothing changed.
- `share row exclusive` locks on `script_lines`, `script_scenes` and `recordings` (`991-993`) cover the whole table, not one production.

**Measurement.** Postgres 16 with all migrations applied, five runs each, median (range):

| Script | HEAD | Prototype |
|---|---|---|
| 1,200 lines, no recordings | 96 ms (72–109) | 32 ms (27–39) |
| 1,200 lines, 1,200 recordings | 461 ms (422–568) | 43 ms (32–46) |
| 4,000 lines, 4,000 recordings | 4,930 ms (4,130–5,370) | 110 ms (93–129) |

While the largest save ran, a recording update in a different production was blocked for 1.7, 4.9 and 3.8 seconds. Supabase's usual statement timeout for signed-in users is 8 seconds (platform default; I did not check this project), so a slower server or larger script could start failing outright.

**Fix.** `bench-performance/F-replace_script_v2.sql`:

```sql
select coalesce(array_agg((value->>'id')::uuid), '{}') into line_ids
  from jsonb_array_elements(p_lines);
-- in the recorded-line check and the delete:
and sl.id <> all (line_ids)
```

It also skips the reorder step when no order changed, and updates only rows that differ.

The prototype **keeps** the table locks. Replace them separately with a per-production lock, such as `pg_advisory_xact_lock(hashtextextended(p_production_id::text, 0))`. The `enforce_recording_line_reference` trigger must take the same lock (shared), or a recording could be added for a line being deleted.

**Risk.** This function protects against data loss. Ship the query change first, and test the lock change with two concurrent sessions.

**Confirm.** Replay `pg_seed.sql`, `pg_replace.sql` and `pg_replace_v2.sql`.

---

### F5 (P2) — OCR models load at every launch and are never released

**What the user feels.** Nothing directly. The app holds more memory all the time, so it is more likely to be killed in the background, or during rehearsal on a 2–3 GB tablet after an import.

**Cause.** Both plugins open two ONNX sessions as soon as they attach (`ios/Runner/PaddleOcrPlugin.swift:98-105`, `135-173`; `android/app/src/main/kotlin/com/tiltastech/lineguide/PaddleOcrPlugin.kt:84-100`, `143-204`). Android also reads the 31 MB of model files into Java byte arrays first. Nothing closes the sessions while the app runs. Most users import a script rarely, and joined cast members may never do it.

**Measurement.** Same model files, ONNX Runtime 1.29 on x86, memory above baseline, three runs that agreed within 2 MB:

| Variant | Sessions open | After 2 pages | Idle afterwards |
|---|---|---|---|
| HEAD: sessions kept | +62 MB | +329 MB | **+302 MB** |
| Sessions closed after use | +62 MB | +329 MB | **+17 MB** |
| Memory arena disabled | +61 MB | +106 MB | +50 MB |

Page inputs were synthetic. Phone figures will differ, but holding the arena until the session closes is how ONNX Runtime works on every platform.

**Fix.** Load on the first OCR call and close after about 60 seconds without one. Android already queues calls while models load; iOS already runs everything on one serial queue, so a load check at the top of each job is enough.

```swift
inferenceQueue.async {
  self.idleRelease?.cancel()
  if !self.ready { self.loadModels(registrar: self.registrar) }
  // ... run OCR ...
  self.scheduleRelease(after: 60)   // detModel = nil; recModel = nil; ready = false
}
```

Disabling the arena would lower the peak during import too. My OCR timings for it were too noisy to call (2.13–2.46 s against 1.98–2.15 s), so time it on a device.

**Risk.** The first OCR call pays the load (180–320 ms here, longer on a slow tablet). Do not release mid-document.

**Confirm.** Compare memory in Instruments or `adb shell dumpsys meminfo` at launch, after an import, and two minutes later.

---

### F6 (P2) — Speech models are never unloaded, and nothing reacts to memory pressure

**What the user feels.** The app can restart when returning to it, or be killed on small devices.

**Cause.** `_initializeMlServices` loads Kokoro at launch (`lib/main.dart:199-201`). The Live Line Matching recognizer starts with rehearsal, and nothing in the app calls its `stop()`. `unloadKokoro` is reachable only from settings (`ai_models_screen.dart:173, 530`; `model_download_screen.dart:406`). It calls only the MLX channel (`tts_service.dart:1204-1212`), so on Android it does not free the ONNX model. I found no handler for memory warnings in the Dart, Swift or Kotlin code.

**Fix.**
1. Implement `didHaveMemoryPressure` in one app-level observer. When not rehearsing, unload Kokoro and stop Live ASR; always release OCR (F5).
2. Make `unloadKokoro` stop `KokoroOnnxService` on Android.
3. Stop Live ASR a minute or two after leaving rehearsal.
4. Consider loading Kokoro when a production opens rather than at launch.

**Risk.** Unloading too eagerly adds a wait before the next rehearsal, so keep the grace period.

**Confirm.** I could not measure the size of the speech models in memory. Use the app's own memory log (`debug_log_service.dart:224-231`) before and after.

---

### F7 (P2) — One edited line rewrites and re-uploads the whole script

**What the user feels.** Data and battery use while editing, and slow syncing on weak connections. The local part is not visible.

**Cause.** 800 ms after each edit, `persistScript` (`lib/providers/production_providers.dart:784-822`) deletes and reinserts every line and scene locally (`918-919`), writes a JSON copy of the script to SharedPreferences (`921-934`), and uploads all rows (`1165-1225`).

**Measurement.** Real repository and file database, debug build, median of nine:

| Step | 1,200 lines | 4,000 lines |
|---|---|---|
| Local save, HEAD | 33 ms (22 ms UI stall) | 82 ms (46 ms stall) |
| Local save, changed rows only (prototype) | 1.8 ms | 3.4 ms |
| JSON backup size | 339 KB | 1.14 MB |
| **Upload per edit** | **480 KB** | **1.61 MB** |

A release build will be faster locally. The upload is the real cost: at 1 Mbit/s, 480 KB takes about four seconds, per edit.

The backups also load before the first frame, because SharedPreferences is read before `runApp` (`main.dart:48`). Decoding is cheap: 1.6 ms for one 1,200-line backup and 32 ms for five of 4,000 lines.

**Fix.** In order of value:
1. Add a `save_script_changes(production_id, base_revision, changed_lines, deleted_ids)` RPC. `productions.script_revision` already exists; fall back to `replace_script` when the revision does not match. Text edits then upload about 400 bytes.
2. Until then, wait longer before uploading (5–10 seconds, plus on leaving the screen) while keeping the 800 ms local save.
3. Compare with the last saved list by object identity locally. `_updateLine` reuses unchanged `ScriptLine` objects, so this is cheap.
4. Move the backup to a file and write it when leaving the editor.

**Risk.** Partial saves need the revision check, or two devices can interleave edits.

**Confirm.** `save_and_match_bench_test.dart`, and the `persist_script` trace you already collect.

---

### F8 (P2) — The source-page highlight runs OCR again on a page already read at import

**What the user feels.** "Locating line…" for several seconds when checking a line against the scan. A comment in the Android plugin gives about 4.2 seconds per page on a Galaxy A35 (`PaddleOcrPlugin.kt:695`).

**Cause.** `_locateHighlight` runs OCR on the page to find the text position (`lib/features/script_import/pdf_page_view.dart:251-285`). Results are cached only inside that widget (`:69`). The script editor keys the widget by line (`script_editor_screen.dart:562, 993`), so selecting another line **on the same page** opens the PDF, renders and runs OCR again. The import review screen reuses its widget and repeats the work only once per page.

**Fix.**
1. Quick: move the cache to a small shared map keyed by path, modification time and page (20 pages is plenty), and share requests already in progress. This removes the repeats in the editor.
2. Better: keep the positions found during import. Android currently drops `top` and `height` from the import payload (`PaddleOcrPlugin.kt:545-552`).

**Expected gain.** Repeat selections on a page become immediate; with step 2, so does the first.

**Confirm.** Select three lines on one page and count `ocrPage` calls: three today, one after step 1.

---

### F9 (P2, Suspected) — iOS: audio session and engine are rebuilt on the main thread every turn

**What the user may feel.** A short hitch, or a clipped first word, when the turn passes to the actor.

**Cause.** Each actor line calls `setCategory(.record)` and `setActive(true)`, stops the engine and reinstalls the tap (`ios/Runner/AppleSttPlugin.swift:545-624`). Each AI or recorded line switches back to playback (`playback_session.dart`). My estimate is 100–300 ms per turn, from general experience with these calls rather than a measurement.

**Fix, only if a trace confirms it.** Hold one `.playAndRecord` session (`.defaultToSpeaker`, `.allowBluetoothA2DP`) for the whole rehearsal and skip calls when the category is already right. This changes loudness, routing and echo behaviour, so test speaker, wired and Bluetooth.

**Confirm.** Instruments Time Profiler with signposts around `listen()`.

---

### F10 (P2) — Android: 350 ms of silence is added before most cues that follow the actor

**What the user feels.** Every cue after an actor line longer than about three seconds starts a third of a second late.

**Cause.** Output counts as cold after three seconds without playback (`tts_service.dart:54-58`). The first chunk is then rewritten with 350 ms of leading silence (`945-963`, `wav_silence.dart:68-90`). The comment says mid-rehearsal output "is already awake", but any longer actor line crosses the limit. The padding fixes a real problem (a clipped first syllable), so do not just remove it. Recordings do not get this padding.

**Fix.** Keep the output awake instead: loop a silent clip on a second player while the actor speaks, then drop the padding for mid-rehearsal cues. Keep it for the first line.

**Risk.** A silent player may affect audio focus or microphone processing on some devices. Test on the Fire tablet first.

**Confirm.** Count `padded the first line with silence` in a rehearsal log. It should appear once.

---

### F11 (P2) — iOS: a mid-line pause restarts recognition with a gap of at least 200 ms

**What the user feels.** After a dramatic pause, the first words of the next phrase may not be recognized, so the match score drops and the line may not advance.

**Cause.** When Apple's recognizer finalizes during a pause, Dart waits 200 ms and starts a new session (`lib/data/services/stt_service.dart:215-232`), which tears the engine down and sets it up again (F9). Audio in between is not recognized. The gap is confirmed by reading; how often words are lost is not.

**Fix.** On iOS, keep the engine and tap running and swap only the recognition request and task. Buffer roughly the last 500 ms of audio and feed it to the new request. `mergeTranscripts` already joins the text.

**Risk.** The replayed audio can duplicate a word at the join.

**Confirm.** Read a line with a three-second pause and compare the transcript before and after.

---

### F12 (P3, Suspected) — Player is stopped and reloaded between chunks of one line

Long lines are split into chunks. Before each one the code calls `_audioPlayer.stop()` and then `setFilePath()` (`tts_service.dart:965-966`). In just_audio, `stop()` releases the native player, so each chunk pays for a new one and there may be an audible gap mid-sentence. **Fix:** append chunks to one playlist as they arrive, or skip `stop()` after the first chunk. **Confirm** by recording the output of a three-chunk line and measuring the gaps.

### F13 (P3) — Android: recorder setup and a join of up to 1.5 s run on the main thread

`startRecording` creates the recorder, encoder and muxer on the main thread (`AndroidSttPlugin.kt:256-329`), and `releaseRecorder` can wait up to 1.5 seconds for the previous capture thread (`491-497`). The normal stop path already avoids this. **Fix:** run start and stop on one background executor and post results back. The order still guarantees the old recorder is released first.

### F14 (P3) — First recording sync saves its manifest only at the end; the cache has no size limit

`recording_sync_service.dart:536` writes the manifest after every download finishes. If the app is killed during a large first sync, the finished downloads are fetched again. **Fix:** call the existing `_saveManifestDebounced()` (`:207`) after each download.

Downloaded recordings are also only removed when a production is removed or the cache is cleared. Showing the size per production in settings, with a clear button, would be enough.

### F15 (P3) — Each uploaded take costs at least four sequential round trips

After the storage upload, `saveRecordingMetadata` reads the previous row, calls the save RPC, then calls the cleanup RPC (`supabase_service.dart:631-678`), plus two calls per replaced file (`766-782`). The queue uploads one take at a time (`sync_queue.dart:550-551`). At 100 ms per round trip that is about 0.3 s per take on top of the upload. **Fix:** let `save_recording_metadata` look up the previous row itself, and run cleanup once when the queue drains.

### F16 (P3) — Web editor redraws every line on every click, with a quadratic colour lookup

`render()` rebuilds the whole script and all its listeners on each selection or edit. For each line, `charColor` recounts every character's lines (`charColor` and `render` in `web-editor/index.html`).

Headless Chromium, median of five:

| Lines | HEAD script time | HEAD with layout | With colour map | With layout |
|---|---|---|---|---|
| 1,200 | 51 ms | 111 ms | 22 ms | 90 ms |
| 4,000 | 311 ms | 512 ms | 78 ms | 325 ms |

**Fix:** build the name-to-colour map once at the top of `render()`. Then add `content-visibility: auto; contain-intrinsic-size: auto 40px` to `.script-line` to cut layout cost, and toggle a class for selection instead of redrawing.

The editor also appears unable to save at all; see "For the other reviews".

### F17 (P3) — About 2.6 MB of unused assets ship in the app

`pubspec.yaml` bundles all of `assets/` and `assets/test_scripts/` (`:108`). `castcircleicon.jpeg` (2.4 MB) and `test_scripts/hamlet.txt` (207 KB) are used only by scripts, not by `lib`. **Fix:** move the icon to a folder that is not bundled, update `scripts/generate-icons.py` and `scripts/play-preflight.sh`, and remove the `test_scripts` entry. The other large files (31 MB of OCR models, about 19 MB of iOS pronunciation data) are in use.

### F18 (P3) — `script_lines` is published to realtime but nothing subscribes

`20260314120000_add_script_lines.sql:48` adds the table to `supabase_realtime`. The app does not subscribe to script changes. Each save on HEAD writes every row twice (F4), so a 4,000-line save sends about 8,000 row changes through replication for nobody. **Fix:** `alter publication supabase_realtime drop table public.script_lines;`. If you later want live script updates, publish `productions.script_revision` instead.

---

## For the other reviews

I found these on the way. They are correctness problems rather than performance.

- **The web editor cannot save with the current migrations** (R7 in the reliability review). `20260830120000…sql:180-181` removed the write policies on `script_lines`, but the editor still deletes and inserts rows directly (`saveToCloud`). As the signed-in organizer on my local copy, the delete affected 0 rows and the insert failed with "new row violates row-level security policy". It needs to call `replace_script`. I did not check which migrations are live.
- **Scripts over 1,000 lines may be cut short for the cast** (R1, where it was reproduced). `fetchScriptLines` (`supabase_service.dart:804-812`) and `fetchRecordings` (`612-626`) have no paging, and `supabase/config.toml:18` limits responses to 1,000 rows. The web editor loads scripts the same way. If its save were repaired without paging, it could delete or reject the missing lines.
- **The highlight can stay on the previous line** (U31 in the usability review). `PdfPageView.didUpdateWidget` (`pdf_page_view.dart:88-98`) ignores a changed `highlightText` when the page is the same. This affects the OCR review screen.

## Measurements appendix

**Environment.** Linux x86-64 VM, 4 cores shared with two other reviews, load average 2–7. Flutter 3.44.9, Dart 3.12.2, for every Dart number. Prefer the ratios to the absolute values.

| Benchmark | Build | Result |
|---|---|---|
| Script parser, *Hamlet* (204 KB, 1,394 lines) | AOT | 209 ms median (189–252) |
| Script parser, *Cherry Orchard* (412 KB, 1,474 lines) | AOT | 151 ms (148–175) |
| Script parser, *Macbeth* (102 KB, 875 lines) | AOT | 126 ms (123–130) |
| Script parser, *Pride and Prejudice* (134 KB, 1,142 lines) | AOT | 81 ms (76–82) |
| Load script from database, 1,200 / 4,000 lines | JIT | 20 / 38 ms |
| Vocabulary build at rehearsal start | JIT | 26 ms |
| Voice assignment | JIT | 1.2 ms |
| Correct and score one partial, 136-word speech | JIT | 0.43 ms median, 1.6 ms p99 |
| Log redaction / log append, per call | JIT | 20 / 8 µs |
| Member reads 4,000 script lines through RLS | Postgres 16 | 25–44 ms |
| Member reads 4,000 recordings through RLS | Postgres 16 | 19–41 ms |
| OCR sessions load | x86 | 182 and 319 ms (two runs) |

I also ran *Hamlet* repeated two and four times. The parser returned the same 1,394 lines each time, so those runs say nothing about scaling.

Sources are in `bench-performance/`:

- F1: `kokoro_prefetch_delivery_test.dart`, `F1-prefetch-ownership.patch`
- F2: `android_onlevel_test.dart`
- F4: `pg_stub.sql`, `pg_seed.sql`, `pg_read.sql`, `pg_replace.sql`, `pg_replace_v2.sql`, `F-replace_script_v2.sql`
- F5: `ort_memory.py`, `ort_release.py`
- F7 and matching: `save_and_match_bench_test.dart`
- Parser: `parser_bench.dart`
- F16: `web_editor_bench.js`

## What is already fast or well handled

- **Startup:** only SharedPreferences is awaited before `runApp`; everything else runs in the background.
- **Rehearsal screen:** mic level, score and transcript use `ValueNotifier`s, so only small parts repaint. Per-partial matching is far below one frame.
- **Lists:** the script editor, OCR review and scene lists build lazily, with memoized filters and counts.
- **Database:** background isolate, WAL, sensible indexes, atomic saves. RLS adds little to reads.
- **Heavy work off the UI thread:** parsing, confidence scoring, JSON encoding, Kokoro ONNX and Live ASR.
- **OCR import:** results arrive page by page, with bounded batches, capped threads and spinning disabled.
- **PDF viewer:** reuses the document, renders at display size and caches four pages.
- **Sync:** four parallel transfers, recordings usable as they arrive, and a queue that survives restarts.
- **Model downloads:** iOS progress events are throttled.

## Suggested fix order

1. **F1, F2, F3** together: small changes that most improve rehearsal. Add both contract tests.
2. **F4** query change, with **F18** in the same migration. Per-production locks follow separately.
3. **F5**, then **F6**: OCR release first, then one memory-pressure handler for everything.
4. **F8** shared cache, **F14**, **F17**: quick wins.
5. **F7**: longer upload delay now, incremental save RPC later. Decide this alongside the web editor's save fix, since both need the same RPC.
6. Take one iPhone trace and one Android trace, then decide on **F9–F13**.
7. **F15, F16** when convenient.

## Coverage and limits

**Run:** the TTS, STT channel, repository, parser and matching code; all migrations on a local Postgres 16; the OCR models; the web editor with its network stubbed. The live backend was never contacted.

**Read:** startup, rehearsal, TTS, STT, sync, recording cache, script editor and import review, PDF viewer, home and production hub, the iOS and Android speech and OCR plugins, the iOS Kokoro service, migrations and Android build configuration.

**Lightly covered or not covered:** recording studio, cast manager, history and settings screens; the ML Kit fallback; the text-PDF plugin; the macOS runner; analytics overhead; the Kokoro model code itself. I suggest no change to its numerics, since output there may need to stay bit-exact.

**Not measured:** anything on a real device, including audio gaps, time to first sound, frame times, memory limits, battery, startup time and final app size. F9 and F12 depend on that. No installed package was missing for this work, and the network policy blocked nothing I needed.
