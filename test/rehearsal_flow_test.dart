import 'dart:io';

import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/features/rehearsal/rehearsal_history_screen.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/features/rehearsal/rehearsal_settings.dart';
import 'package:castcircle/features/settings/settings_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_just_audio.dart';
import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  late RehearsalHarness app;
  setUp(() async => app = await RehearsalHarness.create());
  tearDown(() => RehearsalScreen.debugRecordOnlyCapture = null);

  const cue = 'Who is there in the dark?';
  const mine = 'Nay answer me, stand and unfold yourself.';
  const reply = 'Long live the king.';
  const mine2 = 'You come most carefully upon your hour.';
  final script = scriptOf([
    scriptLine(0, 'BERNARDO', cue),
    scriptLine(1, 'FRANCISCO', mine),
    scriptLine(2, 'BERNARDO', reply),
    scriptLine(3, 'FRANCISCO', mine2),
  ]);

  group('without speech recognition', () {
    testWidgets('Next line gets the actor through the scene', (tester) async {
      app.speech.allowed = false;
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 7));
      expect(app.lineIndex, 1);
      expect(find.textContaining("Can't hear you."), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await app.tap(tester, 'Fix in Settings');
      expect(app.speech.calls, contains('openAppSettings'));

      await app.tap(tester, 'Next line');
      expect(app.lineIndex, 2);
      expect(find.textContaining("Can't hear you."), findsNothing);
      await app.settle(tester, const Duration(seconds: 3));
      expect(app.lineIndex, 3);
      await app.tap(tester, 'Next line');
      await app.settle(tester);

      expect(app.state, RehearsalState.sceneComplete);
      expect(find.text('Not scored'), findsOneWidget);
      expect(find.text('Score'), findsNothing);
      final session = app.read(rehearsalHistoryProvider).single;
      expect(session.isScored, isFalse);
      expect(session.struggledLines, isEmpty);
      await app.close(tester);
    });

    testWidgets('allowing it in Settings brings listening back', (
      tester,
    ) async {
      app.speech.allowed = false;
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 7));
      app.speech.allowed = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await app.settle(tester);
      expect(app.state, RehearsalState.listeningForMe);
      expect(find.textContaining("Can't hear you."), findsNothing);
      await app.close(tester);
    });

    testWidgets('a refused microphone is no different', (tester) async {
      app.speech.microphoneRefused = true;
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 7));
      expect(app.lineIndex, 1);
      expect(find.textContaining("Can't hear you."), findsOneWidget);
      expect(app.speech.calls, isNot(contains('listen')));

      app.speech.microphoneRefused = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await app.settle(tester);
      expect(app.state, RehearsalState.listeningForMe);
      expect(app.speech.openPath, isNotNull, reason: 'and records');
      await app.close(tester);
    });

    testWidgets('an input that keeps changing does not restart for ever', (
      tester,
    ) async {
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 1));
      Future<bool> listensAgain() async {
        final before = app.speech.session;
        await app.speech.changeInput(tester);
        for (var i = 0; i < 20; i++) {
          await app.settle(tester, const Duration(milliseconds: 200));
          if (app.speech.session != before) return true;
        }
        return false;
      }

      // Headphones being connected.
      for (var i = 0; i < 3; i++) {
        expect(await listensAgain(), isTrue);
      }
      expect(find.textContaining('Stopped listening.'), findsNothing);

      for (var i = 0; i < 10 && await listensAgain(); i++) {}
      expect(find.textContaining('Stopped listening.'), findsOneWidget);
      expect(app.lineIndex, 1);
      await app.close(tester);
    });

    testWidgets('a recognizer that keeps failing is reported', (tester) async {
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 1));
      expect(app.state, RehearsalState.listeningForMe);
      for (var i = 0; i < 10 && app.speech.session != null; i++) {
        await app.speech.fail(tester);
        app.speech.session = null;
        await app.settle(tester, const Duration(seconds: 1));
      }
      expect(app.lineIndex, 1);
      expect(find.textContaining('Stopped listening.'), findsOneWidget);
      expect('listen'.allMatches(app.speech.calls.join(' ')).length, 3);
      expect(app.speech.openPath, isNull);

      await app.tap(tester, 'Listen again');
      await app.settle(tester);
      expect(app.state, RehearsalState.listeningForMe);
      await app.speech.say(tester, mine);
      await app.settle(tester, const Duration(seconds: 1));
      expect(app.lineIndex, greaterThan(1));
      await app.close(tester);
    });

    testWidgets('Android: a refused microphone also leaves Next line', (
      tester,
    ) async {
      RehearsalScreen.debugRecordOnlyCapture = true;
      app.speech.allowed = false;
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 3));
      expect(app.lineIndex, 1);
      expect(find.textContaining("Can't hear you."), findsOneWidget);
      await app.tap(tester, 'Next line');
      expect(app.lineIndex, 2);
      await app.close(tester);
    });
  });

  testWidgets('Android without live matching: moves on, but does not score', (
    tester,
  ) async {
    RehearsalScreen.debugRecordOnlyCapture = true;
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    expect(app.state, RehearsalState.listeningForMe);
    for (var i = 0; i < 8; i++) {
      await app.speech.level(tester, 0.2);
    }
    for (var i = 0; i < 30; i++) {
      await app.speech.level(tester, 0);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
    }
    expect(app.lineIndex, 2);
    await app.tap(tester, 'Leave rehearsal');
    await app.settle(tester);
    // Kept, but only offered: nothing checked what was said.
    expect(find.text('Also save 1 line'), findsOneWidget);
    await tester.tap(find.text('Discard'));
    await app.settle(tester);
    expect(app.read(rehearsalHistoryProvider).single.isScored, isFalse);
    expect(app.filesIn('.'), isEmpty);
    await app.close(tester);
  });

  group('forgetting a line', () {
    testWidgets('Line? shows the start, then reads it and listens again', (
      tester,
    ) async {
      app.read(playbackSpeedProvider.notifier).state = 1.5;
      await app.open(tester, script, character: 'FRANCISCO', hideMyLines: true);
      await app.settle(tester, const Duration(seconds: 1));
      expect(app.lineIndex, 1);
      expect(find.text(mine), findsNothing);
      app.speechRate = null;

      await app.tap(tester, 'Line?');
      expect(find.text('Nay answer me,…'), findsOneWidget);
      expect(app.state, RehearsalState.listeningForMe);

      app.spoken.clear();
      await app.tap(tester, 'Line?');
      await app.settle(tester, const Duration(milliseconds: 200));
      expect(find.text(mine), findsOneWidget);
      expect(app.state, RehearsalState.prompting);
      expect(app.speech.openPath, isNull, reason: 'must not record the voice');
      await app.settle(tester, const Duration(seconds: 1));
      expect(app.spoken, [mine]);
      expect(app.speechRate, closeTo(0.75, 0.001), reason: '1.5 times 0.5');
      expect(app.state, RehearsalState.listeningForMe);
      expect(app.lineIndex, 1);

      await app.speech.say(tester, mine);
      await app.settle(tester, const Duration(seconds: 3));
      expect(app.lineIndex, 3);
      expect(find.text(mine2), findsNothing, reason: 'help is for one line');
      await app.speech.say(tester, mine2);
      await app.settle(tester, const Duration(seconds: 3));
      final session = app.read(rehearsalHistoryProvider).single;
      expect(session.lineAttempts.map((a) => a.prompted), [true, false]);
      expect(session.completedLines, 1);
      await app.close(tester);
    });

    testWidgets('by default silence prompts before it moves on', (
      tester,
    ) async {
      await app.open(tester, script, character: 'FRANCISCO', hideMyLines: true);
      await app.settle(tester, const Duration(milliseconds: 5500));
      expect(app.lineIndex, 1);
      expect(find.text('Nay answer me,…'), findsOneWidget);
      await app.settle(tester, const Duration(seconds: 9));
      expect(app.lineIndex, greaterThan(1));
      await app.close(tester);
    });

    testWidgets('Move on keeps the five seconds', (tester) async {
      app.container
          .read(quietBehaviorProvider.notifier)
          .choose(QuietBehavior.moveOn);
      await app.open(tester, script, character: 'FRANCISCO');
      expect(app.lineIndex, 1);
      await app.settle(tester, const Duration(seconds: 6));
      expect(app.lineIndex, 3);
      await app.close(tester);
    });

    testWidgets('Wait for me stays', (tester) async {
      app.container
          .read(quietBehaviorProvider.notifier)
          .choose(QuietBehavior.waitForMe);
      await app.open(tester, script, character: 'FRANCISCO');
      await app.settle(tester, const Duration(seconds: 60));
      expect(app.lineIndex, 1);
      expect(app.state, RehearsalState.listeningForMe);
      await app.close(tester);
    });
  });

  testWidgets('paused: the main button resumes, Next moves on', (tester) async {
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    expect(app.lineIndex, 1);
    await app.tap(tester, 'Pause');
    expect(app.state, RehearsalState.paused);
    await app.tap(tester, 'Resume');
    await app.settle(tester);
    expect(app.state, RehearsalState.listeningForMe);
    expect(app.lineIndex, 1);
    await app.tap(tester, 'Pause');
    await app.tap(tester, 'Next');
    expect(app.lineIndex, 2);
    await app.close(tester);
  });

  testWidgets('a phone call pauses, and Resume goes on from there', (
    tester,
  ) async {
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    await app.speech.interrupt();
    await app.settle(tester);
    expect(app.state, RehearsalState.paused);
    expect(app.speech.openPath, isNull);
    expect(
      find.text('Audio was interrupted. Tap Resume to carry on.'),
      findsOneWidget,
    );
    await app.tap(tester, 'Resume');
    await app.settle(tester);
    expect(app.state, RehearsalState.listeningForMe);
    expect(app.lineIndex, 1);
    await app.close(tester);
  });

  testWidgets('Android: a microphone that dies mid-line is reported', (
    tester,
  ) async {
    RehearsalScreen.debugRecordOnlyCapture = true;
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    expect(app.state, RehearsalState.listeningForMe);
    await app.speech.loseRecording(tester);
    expect(find.textContaining('Stopped listening.'), findsOneWidget);
    expect(app.state, RehearsalState.ready);
    await app.settle(tester, const Duration(seconds: 20));
    expect(app.lineIndex, 1, reason: 'the actor decides');

    await app.tap(tester, 'Listen again');
    await app.settle(tester);
    expect(app.state, RehearsalState.listeningForMe);
    expect(app.speech.openPath, isNotNull);
    await app.close(tester);
  });

  testWidgets('a recording that is over cannot end the next line', (
    tester,
  ) async {
    final file = File('${app.root.path}/castmate.wav')
      ..writeAsBytesSync(List.filled(64, 0));
    app.container.read(recordingsProvider.notifier).loadFromMap({
      script.lines[0].id: Recording(
        id: 'r0',
        scriptLineId: script.lines[0].id,
        character: 'BERNARDO',
        localPath: file.path,
        durationMs: 1000,
        recordedAt: DateTime(2026),
      ),
    });
    app.voiceTakes = const Duration(seconds: 5);
    await app.open(tester, script, mode: RehearsalMode.readthrough);
    await app.settle(tester, const Duration(seconds: 1));
    expect(app.spoken, [mine], reason: 'the computer voice has the next line');
    expect(app.lineIndex, 1);
    FakeAudioPlayer.interruptAll();
    await app.settle(tester, const Duration(milliseconds: 500));
    expect(app.lineIndex, 1);
    await app.settle(tester, const Duration(seconds: 5));
    expect(app.lineIndex, 2, reason: 'and still ends by itself');
    await app.close(tester);
  });

  testWidgets('Restart can be undone, scores included', (tester) async {
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    await app.speech.say(tester, mine);
    await app.settle(tester, const Duration(seconds: 3));
    expect(app.lineIndex, 3);

    await app.tap(tester, 'Restart');
    expect(app.lineIndex, 0);
    await app.tap(tester, 'Undo');
    await app.settle(tester);
    expect(app.lineIndex, 3);
    await app.speech.say(tester, mine2);
    await app.settle(tester, const Duration(seconds: 3));
    expect(find.text('2 of 2 lines matched'), findsOneWidget);
    await app.close(tester);
  });

  testWidgets('leaving mid-scene is remembered as a partial session', (
    tester,
  ) async {
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    await app.tap(tester, 'Skip');
    await app.settle(tester, const Duration(milliseconds: 200));
    await app.tap(tester, 'Leave rehearsal');
    await app.settle(tester);
    expect(find.text('HUB'), findsOneWidget);
    final session = app.read(rehearsalHistoryProvider).single;
    expect((session.stoppedAtLine, session.sceneLineCount), (3, 4));
    await app.close(tester);
  });

  testWidgets('listening ends without a score and offers to rehearse', (
    tester,
  ) async {
    await app.open(
      tester,
      script,
      character: 'FRANCISCO',
      mode: RehearsalMode.readthrough,
    );
    expect(find.text('LISTEN'), findsOneWidget);
    await app.settle(tester, const Duration(seconds: 8));
    expect(find.text('You listened to 4 lines'), findsOneWidget);
    expect(find.text('Score'), findsNothing);

    await tester.ensureVisible(find.text('Now rehearse it'));
    await tester.tap(find.text('Now rehearse it'));
    await app.settle(tester, const Duration(seconds: 2));
    expect(app.read(rehearsalModeProvider), RehearsalMode.sceneReadthrough);
    expect(app.state, RehearsalState.listeningForMe);
    await app.close(tester);
  });

  testWidgets('headset buttons do nothing once the scene is over', (
    tester,
  ) async {
    await app.open(tester, script, mode: RehearsalMode.readthrough);
    await app.settle(tester, const Duration(seconds: 8));
    expect(app.state, RehearsalState.sceneComplete);
    final index = app.lineIndex;
    await app.headset(tester, 'skip');
    await app.headset(tester, 'playPause');
    expect(app.lineIndex, index);
    expect(app.state, RehearsalState.sceneComplete);
    await app.close(tester);
  });

  testWidgets('headset buttons wait while the actor is asked about takes', (
    tester,
  ) async {
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    await app.speech.say(tester, mine);
    await app.settle(tester, const Duration(seconds: 3));
    expect(app.lineIndex, 3);
    app.speech.finishing = const Duration(milliseconds: 300);
    await app.speech.say(tester, 'You come');
    await app.tap(tester, 'Leave rehearsal');

    // Before the question, while it is up, and after the answer.
    Future<void> pressAll(String when) async {
      final spoken = app.spoken.length;
      for (final command in ['skip', 'jumpBack', 'playPause']) {
        await app.headset(tester, command);
        await app.settle(tester, const Duration(milliseconds: 700));
        expect(app.lineIndex, 3, reason: '$command $when');
        expect(app.state, RehearsalState.paused, reason: '$command $when');
        expect(app.speech.openPath, isNull, reason: '$command $when');
      }
      expect(app.spoken.length, spoken, reason: when);
    }

    await app.headset(tester, 'skip');
    expect(app.lineIndex, 3);
    await app.settle(tester);
    expect(find.text('Stay here'), findsOneWidget);
    await pressAll('with the question open');

    await tester.tap(find.text('Discard'));
    await tester.pump();
    await app.headset(tester, 'skip');
    expect(app.lineIndex, 3, reason: 'on the way out');
    await app.settle(tester);
    expect(find.text('HUB'), findsOneWidget);
    await app.close(tester);
  });

  testWidgets('skipping while a recording loads does not play it late', (
    tester,
  ) async {
    Recording recordingOf(int line) {
      final file = File('${app.root.path}/castmate$line.wav')
        ..writeAsBytesSync(List.filled(64, 0));
      return Recording(
        id: 'r$line',
        scriptLineId: script.lines[line].id,
        character: script.lines[line].character,
        localPath: file.path,
        durationMs: 1000,
        recordedAt: DateTime(2026),
      );
    }

    app.container.read(recordingsProvider.notifier).loadFromMap({
      for (final i in [0, 1, 2, 3]) script.lines[i].id: recordingOf(i),
    });
    await app.open(tester, script, mode: RehearsalMode.readthrough);
    // Skip through quickly: each load is overtaken by the next.
    await app.tap(tester, 'Restart');
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 420));
      if (app.lineIndex < 3) await app.tap(tester, 'Next');
    }
    FakeAudioPlayer.played.clear();
    app.spoken.clear();
    await app.settle(tester, const Duration(seconds: 6));
    expect(app.state, RehearsalState.sceneComplete);
    expect(app.spoken, isEmpty, reason: 'no fallback voice over a recording');
    expect(FakeAudioPlayer.played.length, lessThanOrEqualTo(2));
    await app.close(tester);
  });
}
