import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/recording_paths.dart';
import 'package:castcircle/data/services/sync_queue.dart';
import 'package:castcircle/features/recording_studio/recording_sharing.dart';
import 'package:castcircle/features/recording_studio/studio_recorder.dart';
import 'package:castcircle/main.dart' show databaseProvider;
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:record/record.dart';

import 'support/app_harness.dart';
import 'support/recording_fakes.dart';

void main() {
  late FakeRecorder recorder;
  late SyncQueue queue;
  late FakePlayer player;

  ScriptLine line(String id, String character, String text, int index) =>
      ScriptLine(
        id: id,
        act: 'ACT I',
        scene: 'Scene 1',
        lineNumber: index,
        orderIndex: index,
        character: character,
        text: text,
        lineType: LineType.dialogue,
      );

  ParsedScript scriptOf(List<ScriptLine> lines) => ParsedScript(
    title: 'Play',
    lines: lines,
    characters: const [
      ScriptCharacter(name: 'ANNA', colorIndex: 0, lineCount: 3),
    ],
    scenes: const [],
    rawText: '',
  );

  final threeLines = scriptOf([
    line('a', 'ANNA', 'First line', 0),
    line('b', 'ANNA', 'Second line', 1),
    line('c', 'ANNA', 'Third line', 2),
  ]);

  setUp(() {
    recorder = FakeRecorder();
    player = FakePlayer();
    queue = SyncQueue.forTesting(SlowUploads());
  });
  tearDown(() => queue.stop());

  Future<AppHarness> openStudio(
    WidgetTester tester, {
    ParsedScript? script,
    String character = 'ANNA',
    List<String> recorded = const [],
    String? openOn,
    Size size = const Size(390, 844),
    double textScale = 1,
    bool shared = true,
  }) async {
    final app = await AppHarness.pump(
      tester,
      size: size,
      textScale: textScale,
      production: shared
          ? testProduction(organizerId: 'organizer')
          : testProduction(),
      script: script ?? threeLines,
      overrides: [
        studioRecorderFactoryProvider.overrideWithValue(() => recorder),
        takePlayerFactoryProvider.overrideWithValue(() => player),
        recordingUploadQueueProvider.overrideWithValue(queue),
      ],
    );
    final recordings = app.container.read(recordingsProvider.notifier);
    await tester.runAsync(() async {
      await recordings.loadForProduction('p1');
      final folder = await RecordingPaths.directory();
      for (final id in recorded) {
        final file = File(p.join(folder.path, '$id.m4a'))
          ..writeAsBytesSync(List.filled(2048, 1));
        await recordings.add(
          Recording(
            id: 'old-$id',
            scriptLineId: id,
            character: character,
            localPath: file.path,
            remoteUrl: 'https://example.test/old-$id.m4a',
            durationMs: 1000,
            recordedAt: DateTime(2026),
          ),
        );
      }
    });
    app.container.read(recordingCharacterProvider.notifier).state = character;
    app.container.read(recordingStudioLineProvider.notifier).state = openOn;
    await app.open('/recording-studio');
    return app;
  }

  Map<String, Recording> takes(AppHarness app) =>
      app.container.read(recordingsProvider);

  List<String> filesIn(AppHarness app) => Directory(
    p.join(app.documents.path, 'recordings'),
  ).listSync().map((entry) => p.basename(entry.path)).toList()..sort();

  Future<void> tapTip(AppHarness app, String tooltip) async {
    await app.tester.tap(find.byTooltip(tooltip));
    await app.settle();
  }

  /// Saving waits on real files and the database, which take longer on a busy
  /// computer.
  Future<void> waitFor(AppHarness app, Finder finder) async {
    for (var i = 0; i < 20 && finder.evaluate().isEmpty; i++) {
      await app.settle(2);
    }
    expect(finder, findsOneWidget);
  }

  testWidgets('a first take is saved in its own file and queued', (t) async {
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    expect(recorder.recording, isTrue);
    expect(
      p.basename(recorder.path!),
      startsWith(RecordingPaths.partialPrefix),
    );
    expect(takes(app), isEmpty);

    await tapTip(app, 'Stop recording');
    final take = takes(app)['a']!;
    expect(File(take.localPath).lengthSync(), 4096);
    expect(filesIn(app), [p.basename(take.localPath)]);
    expect(p.basename(take.localPath), matches(r'^a-.+\.m4a$'));
    expect(queue.pending.single.localPath, take.localPath);
    expect(find.text('Keep new'), findsNothing);
    await app.close();
    expect(recorder.disposed, isTrue);
  });

  testWidgets('a failed re-recording leaves the old take playable', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    recorder.audio = const [];

    await tapTip(app, 'Record again');
    // The old file is intact while the new one is being written.
    expect(File(old.localPath).lengthSync(), 2048);
    await tapTip(app, 'Stop recording');

    expect(takes(app)['a'], same(old));
    expect(filesIn(app), ['a.m4a']);
    expect(File(old.localPath).lengthSync(), 2048);
    expect(queue.pending, isEmpty);
    expect(find.textContaining('nothing was saved'), findsOneWidget);
    await app.close();
  });

  testWidgets('a recorder that hands back no file keeps the old take', (
    t,
  ) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    recorder.losesFile = true;
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    expect(takes(app)['a'], same(old));
    expect(filesIn(app), ['a.m4a']);
    expect(find.textContaining('nothing was saved'), findsOneWidget);
    expect(find.text('Keep new'), findsNothing);
    await app.close();
  });

  testWidgets('a take that cannot be stored leaves the old one', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    await tapTip(app, 'Record again');
    await t.runAsync(
      () => app.container
          .read(databaseProvider)
          .customStatement(
            'CREATE TRIGGER full BEFORE INSERT ON recordings '
            "BEGIN SELECT RAISE(ABORT, 'disk is full'); END",
          ),
    );
    await t.tap(find.byTooltip('Stop recording'));
    await waitFor(app, find.textContaining("Couldn't save that take"));
    expect(takes(app)['a'], same(old));
    expect(filesIn(app), ['a.m4a']);
    expect(File(old.localPath).lengthSync(), 2048);
    expect(queue.pending, isEmpty);
    expect(find.text('Keep new'), findsNothing);
    await app.close();
  });

  testWidgets('takes in a production that is not shared stay here', (t) async {
    final app = await openStudio(t, shared: false);
    await tapTip(app, 'Record');
    await tapTip(app, 'Stop recording');
    expect(takes(app).keys, ['a']);
    expect(queue.pending, isEmpty);
    await app.close();
  });

  testWidgets('a phone call ends the recording, saves it and says so', (
    t,
  ) async {
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    recorder.interrupt();
    await app.settle();
    expect(recorder.recording, isFalse);
    expect(takes(app).keys, ['a']);
    expect(find.byTooltip('Stop recording'), findsNothing);
    await waitFor(app, find.textContaining('Recording was interrupted'));

    // Also once stopped, when it means nothing.
    recorder.interrupt();
    await app.settle();
    expect(find.byTooltip('Record again'), findsOneWidget);
    await app.close();
  });

  testWidgets('an interrupted re-recording still leaves the choice', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    await tapTip(app, 'Record again');
    recorder.interrupt();
    await waitFor(app, find.text('Keep old'));
    await app.close();
  });

  testWidgets('an interruption that leaves nothing is not called saved', (
    t,
  ) async {
    final app = await openStudio(t);
    recorder.audio = const [];
    await tapTip(app, 'Record');
    recorder.interrupt();
    await waitFor(app, find.textContaining('nothing was saved'));
    expect(find.textContaining('interrupted'), findsNothing);
    await app.close();
  });

  testWidgets('one interruption reported twice ends one take', (t) async {
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    recorder.interrupt();
    recorder.interrupt();
    await waitFor(app, find.textContaining('Recording was interrupted'));
    recorder.interrupt();
    await app.settle();
    expect(takes(app).keys, ['a']);
    expect(filesIn(app), hasLength(1));
    expect(find.byTooltip('Record again'), findsOneWidget);
    await app.close();
  });

  for (final early in [true, false]) {
    testWidgets('a microphone that cannot be opened ends the take '
        '${early ? 'before' : 'after'} the recorder says it runs', (t) async {
      final app = await openStudio(t, recorded: ['a'], openOn: 'a');
      final before = filesIn(app);
      recorder.failWhileStarting = early;
      await tapTip(app, 'Record again');
      if (!early) recorder.fail();
      await waitFor(app, find.textContaining('no other app is using'));
      expect(find.textContaining('saved'), findsNothing);
      expect(find.byTooltip('Stop recording'), findsNothing);
      expect(find.text('Keep old'), findsNothing);
      expect(takes(app)['a']!.id, isNotEmpty);
      expect(filesIn(app), before);

      // And the next try works.
      recorder.failWhileStarting = false;
      await tapTip(app, 'Record again');
      expect(find.byTooltip('Stop recording'), findsOneWidget);
      await app.close();
    });
  }

  test('a phone call the recorder does not mention is still noticed', () async {
    final states = StreamController<RecordState>();
    final system = StreamController<AudioInterruptionEvent>();
    var ended = 0;
    final errors = <Object>[];
    final subscription = recorderInterruptions(
      states.stream,
      system.stream,
    ).listen((_) => ended++, onError: errors.add);
    states.add(RecordState.record);
    system.add(AudioInterruptionEvent(true, AudioInterruptionType.unknown));
    system.add(AudioInterruptionEvent(false, AudioInterruptionType.pause));
    await pumpEventQueue();
    expect(ended, 1);
    states.add(RecordState.pause);
    states.addError('microphone is busy');
    system.addError('no audio session');
    await pumpEventQueue();
    expect(ended, 2);
    expect(errors, ['microphone is busy']);
    await subscription.cancel();
    expect(states.hasListener || system.hasListener, isFalse);
  });

  testWidgets('recording overtakes a take that is still loading', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    player.loading = const Duration(milliseconds: 300);
    await t.tap(find.byTooltip('Play recording'));
    await t.pump(const Duration(milliseconds: 30));
    await tapTip(app, 'Record again');
    expect(recorder.recording, isTrue);
    expect(find.byTooltip('Stop recording'), findsOneWidget);
    expect(player.played, isEmpty);
    expect(find.textContaining("Couldn't play"), findsNothing);
    await tapTip(app, 'Stop recording');
    expect(find.text('Keep old'), findsOneWidget);
    await app.close();
  });

  testWidgets('recording after a take was heard to its end', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    await tapTip(app, 'Play recording');
    player.finish();
    await app.settle();
    await tapTip(app, 'Record again');
    expect(player.playing, isFalse);
    // A late word from the player must not end the take on screen.
    player.finish();
    await app.settle();
    expect(recorder.recording, isTrue);
    expect(find.byTooltip('Stop recording'), findsOneWidget);
    await tapTip(app, 'Stop recording');
    expect(find.text('Keep old'), findsOneWidget);
    await app.close();
  });

  testWidgets('a second play is not heard in the recording', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    await tapTip(app, 'Play recording');
    player.finish();
    await app.settle();
    player.played.clear();
    player.loading = const Duration(milliseconds: 300);
    await t.tap(find.byTooltip('Play recording'));
    await t.pump(const Duration(milliseconds: 30));
    await tapTip(app, 'Record again');
    expect(recorder.recording, isTrue);
    expect(player.played, isEmpty);
    expect(find.byTooltip('Stop recording'), findsOneWidget);
    await app.close();
  });

  testWidgets('a take can be played again and again', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    for (var i = 1; i <= 2; i++) {
      await tapTip(app, 'Play recording');
      expect(player.played.length, i);
      expect(find.byTooltip('Stop playing'), findsOneWidget);
      player.finish();
      await app.settle();
      expect(find.byTooltip('Play recording'), findsOneWidget);
    }
    await app.close();
  });

  testWidgets('a take still loading does not play on the next line', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    player.loading = const Duration(milliseconds: 300);
    await t.tap(find.byTooltip('Play recording'));
    await t.pump(const Duration(milliseconds: 30));
    await t.tap(find.text('Next'));
    await app.settle();
    expect(find.text('Second line'), findsOneWidget);
    expect(find.byTooltip('Record'), findsOneWidget);
    expect(player.played, isEmpty);
    await app.close();
  });

  testWidgets('choosing while a take is loading keeps it quiet', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    await t.tap(find.text('New'));
    await app.settle();
    player.finish();
    await app.settle();
    player.played.clear();
    player.loading = const Duration(milliseconds: 300);
    await t.tap(find.text('Old'));
    await t.pump(const Duration(milliseconds: 30));
    await t.tap(find.text('Keep new'));
    await app.settle();
    await t.pump(const Duration(milliseconds: 400));
    expect(player.played, isEmpty);
    await app.close();
  });

  testWidgets('keep old restores the previous take', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    expect(takes(app)['a']!.id, isNot(old.id));
    expect(File(old.localPath).existsSync(), isTrue);
    expect(queue.pending, isEmpty, reason: 'held back until the actor chooses');

    await t.tap(find.text('New'));
    await app.settle();
    await t.tap(find.text('Stop'));
    await app.settle();
    await t.tap(find.text('Old'));
    await app.settle();
    expect(player.played, [takes(app)['a']!.localPath, old.localPath]);

    await t.tap(find.text('Keep old'));
    await app.settle();
    expect(takes(app)['a'], same(old));
    expect(filesIn(app), ['a.m4a']);
    expect(queue.pending, isEmpty);
    expect(find.byTooltip('Record again'), findsOneWidget);
    await app.close();
  });

  /// Makes every database write wait until the returned function is called.
  void Function() holdWrites(AppHarness app) {
    final hold = Completer<void>();
    final database = app.container.read(databaseProvider);
    unawaited(database.transaction(() => hold.future));
    return hold.complete;
  }

  testWidgets('nothing can be recorded until Keep old is finished', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    final fresh = takes(app)['a']!;

    final release = holdWrites(app);
    await t.tap(find.text('Keep old'));
    await app.settle();
    expect(takes(app)['a'], same(fresh));
    expect(File(fresh.localPath).existsSync(), isTrue);
    for (final button in t.widgetList<IconButton>(find.byType(IconButton))) {
      if (button.tooltip == 'Close') continue;
      expect(button.onPressed, isNull, reason: button.tooltip);
    }
    // A second tap, or leaving, waits for the first choice.
    await t.tap(find.text('Keep new'), warnIfMissed: false);
    await tapTip(app, 'Close');
    expect(find.text('First line'), findsOneWidget);
    release();
    await app.settle();

    expect(takes(app)['a'], same(old));
    expect(filesIn(app), ['a.m4a']);
    expect(queue.pending, isEmpty);
    expect(app.location, isNot(contains('/recording-studio')));
    await app.close();
  });

  testWidgets('leaving abruptly does not undo Keep old', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    final release = holdWrites(app);
    await t.tap(find.text('Keep old'));
    await t.pump();
    app.router.go('/');
    await app.settle();
    release();
    await app.settle();
    expect(takes(app)['a'], same(old));
    expect(filesIn(app), ['a.m4a']);
    expect(queue.pending, isEmpty);
    await app.close();
  });

  testWidgets('keep new shares the new take and drops the old file', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    await t.tap(find.text('Keep new'));
    await app.settle();
    final take = takes(app)['a']!;
    expect(filesIn(app), [p.basename(take.localPath)]);
    expect(queue.pending.single.recordingId, take.id);
    await app.close();
  });

  testWidgets('keep old goes up again if the new take already did', (t) async {
    final app = await openStudio(t, recorded: ['a'], openOn: 'a');
    final old = takes(app)['a']!;
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    final fresh = takes(app)['a']!;
    await t.runAsync(
      () => app.container
          .read(recordingsProvider.notifier)
          .markUploaded('p1', 'a', 'https://example.test/new.m4a'),
    );
    await t.tap(find.text('Keep old'));
    await app.settle();

    final restored = takes(app)['a']!;
    expect(restored.localPath, old.localPath);
    expect(restored.remoteUrl, isNull);
    expect(restored.recordedAt.isAfter(fresh.recordedAt), isTrue);
    expect(queue.pending.single.localPath, old.localPath);
    await app.close();
  });

  testWidgets('Next while recording stops, saves and moves on', (t) async {
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    await t.tap(find.text('Next'));
    await app.settle();

    expect(recorder.recording, isFalse);
    expect(takes(app).keys, ['a']);
    expect(find.text('Second line'), findsOneWidget);
    expect(find.text('2 / 3'), findsOneWidget);
    await app.close();
  });

  testWidgets('Next stays on the line when the take could not be saved', (
    t,
  ) async {
    final app = await openStudio(t);
    recorder.audio = const [];
    await tapTip(app, 'Record');
    await t.tap(find.text('Next'));
    await app.settle();
    expect(find.text('1 / 3'), findsOneWidget);
    expect(find.textContaining('nothing was saved'), findsOneWidget);
    await app.close();
  });

  testWidgets('Close and system back save the take, then leave', (t) async {
    for (final systemBack in [false, true]) {
      recorder = FakeRecorder();
      final app = await openStudio(t);
      await tapTip(app, 'Record');
      if (systemBack) {
        await t.binding.handlePopRoute();
        await app.settle();
      } else {
        await tapTip(app, 'Close');
      }
      expect(recorder.recording, isFalse);
      expect(recorder.disposed, isTrue);
      expect(takes(app).keys, ['a']);
      expect(app.location, isNot(contains('/recording-studio')));
      await app.close();
    }
  });

  testWidgets('a screen torn down mid-take still saves it', (t) async {
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    app.router.go('/');
    await app.settle();
    expect(recorder.disposed, isTrue);
    expect(takes(app).keys, ['a']);
    await app.close();
  });

  testWidgets('a script refresh cannot move a take to another line', (t) async {
    final app = await openStudio(t);
    await t.tap(find.text('Next'));
    await app.settle();
    expect(find.text('Second line'), findsOneWidget);
    await tapTip(app, 'Record');

    app.container.read(currentScriptProvider.notifier).state = scriptOf([
      line('new', 'ANNA', 'A line added earlier', 0),
      ...threeLines.lines,
    ]);
    await app.settle();
    expect(find.text('Second line'), findsOneWidget);

    await tapTip(app, 'Stop recording');
    expect(takes(app).keys, ['b']);
    // The new script is picked up now, on the same line.
    expect(find.text('Second line'), findsOneWidget);
    expect(find.text('3 / 4'), findsOneWidget);
    await app.close();
  });

  testWidgets('a shorter script does not break the studio', (t) async {
    final app = await openStudio(t, recorded: ['a', 'b']);
    expect(find.text('Third line'), findsOneWidget);
    app.container.read(currentScriptProvider.notifier).state = scriptOf([
      threeLines.lines.first,
    ]);
    await app.settle();
    expect(find.text('First line'), findsOneWidget);
    expect(find.byTooltip('Record again'), findsOneWidget);
    await app.close();
  });

  testWidgets('opens on the first line without a take, or the one asked for', (
    t,
  ) async {
    var app = await openStudio(t, recorded: ['a']);
    expect(find.text('Second line'), findsOneWidget);
    expect(find.text('Skip'), findsNothing);
    await app.close();

    app = await openStudio(t, recorded: ['a'], openOn: 'c');
    expect(find.text('Third line'), findsOneWidget);
    expect(app.container.read(recordingStudioLineProvider), isNull);
    await app.close();
  });

  testWidgets('a refused microphone says what to do', (t) async {
    recorder.allowed = false;
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    expect(find.text('CastCircle needs the microphone'), findsOneWidget);
    expect(
      find.textContaining(
        Platform.isMacOS ? 'Open System Settings' : 'Open Settings',
      ),
      findsOneWidget,
    );
    await t.tap(find.text('OK'));
    await app.settle();
    recorder.allowed = true;
    await tapTip(app, 'Record');
    expect(recorder.recording, isTrue);
    await app.close();
  });

  testWidgets('a recorder that will not start leaves nothing behind', (
    t,
  ) async {
    recorder.failStart = true;
    final app = await openStudio(t);
    await tapTip(app, 'Record');
    expect(find.textContaining("Couldn't start recording"), findsOneWidget);
    expect(find.textContaining('Bad state'), findsNothing);
    expect(find.byTooltip('Record'), findsOneWidget);
    await app.close();
  });

  testWidgets('old unfinished recordings are removed, fresh ones kept', (
    t,
  ) async {
    late File stale, fresh;
    final app = await openStudio(t);
    app.router.pop();
    await app.settle();
    final folder = Directory(p.join(app.documents.path, 'recordings'));
    stale = File(p.join(folder.path, RecordingPaths.partialFileName('x')))
      ..writeAsBytesSync([1]);
    await t.runAsync(
      () => stale.setLastModified(
        DateTime.now().subtract(const Duration(hours: 2)),
      ),
    );
    fresh = File(p.join(folder.path, RecordingPaths.partialFileName('y')))
      ..writeAsBytesSync([1]);
    await app.open('/recording-studio');
    expect(stale.existsSync(), isFalse);
    expect(fresh.existsSync(), isTrue);
    await app.close();
  });

  for (final layout in layouts.entries) {
    testWidgets('a long speech can be recorded: ${layout.key}', (t) async {
      final script = demoScript();
      final speech = script.linesForCharacter('HAMLET').first;
      expect(speech.text, startsWith('To be, or not to be'));
      final app = await openStudio(
        t,
        script: script,
        character: 'HAMLET',
        recorded: [speech.id],
        openOn: speech.id,
        size: layout.value.$1,
        textScale: layout.value.$2,
      );
      final screen = Offset.zero & layout.value.$1;
      void onScreen(Finder finder) {
        final rect = t.getRect(finder);
        expect(
          screen.contains(rect.topLeft) &&
              screen.contains(rect.bottomRight - const Offset(1, 1)),
          isTrue,
          reason: '$finder at $rect',
        );
      }

      expect(t.takeException(), isNull);
      onScreen(find.byTooltip('Record again'));
      onScreen(find.text('Next'));
      final text = find.textContaining('To be, or not to be');
      final view = t.getSize(find.byType(SingleChildScrollView).last);
      expect(view.height, greaterThan(60));

      // The rest of the speech can be reached, also during a recording.
      await tapTip(app, 'Record again');
      expect(t.takeException(), isNull);
      onScreen(find.byTooltip('Stop recording'));
      final before = t.getTopLeft(text).dy;
      await t.dragFrom(
        t.getCenter(find.byType(SingleChildScrollView).last),
        const Offset(0, -80),
      );
      await app.settle(2);
      expect(t.getTopLeft(text).dy, lessThan(before));

      await tapTip(app, 'Stop recording');
      expect(t.takeException(), isNull);
      onScreen(find.text('Keep new'));
      onScreen(find.text('Keep old'));

      // The next line starts at the top again.
      await t.tap(find.text('Next'));
      await app.settle();
      expect(t.takeException(), isNull);
      final scroll = t.state<ScrollableState>(find.byType(Scrollable).last);
      expect(scroll.position.pixels, 0);
      await app.close();
    });
  }

  testWidgets('studio controls meet the accessibility guidelines', (t) async {
    final handle = t.ensureSemantics();
    final app = await openStudio(t, recorded: ['b']);
    Future<void> check() async {
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(t, meetsGuideline(textContrastGuideline));
    }

    await check();
    expect(
      t.getSemantics(find.byTooltip('Record')),
      matchesSemantics(
        tooltip: 'Record',
        isButton: true,
        hasTapAction: true,
        hasFocusAction: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
      ),
    );
    await tapTip(app, 'Record');
    await check();
    await t.tap(find.text('Next'));
    await app.settle();
    await tapTip(app, 'Record again');
    await tapTip(app, 'Stop recording');
    expect(find.text('Keep new'), findsOneWidget);
    await check();
    handle.dispose();
    await app.close();
  });
}
