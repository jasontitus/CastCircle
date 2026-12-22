// The actor's recorded lines, from the microphone to the saved file. Every
// "recording" here contains the words said while it was open, so a take filed
// under the wrong line, or two attempts run together, shows up as wrong text.
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  late RehearsalHarness app;
  setUp(() async => app = await RehearsalHarness.create());
  tearDown(() => RehearsalScreen.debugRecordOnlyCapture = null);

  const first = 'first line of mine tonight';
  const second = 'second speech entirely different words';
  final script = scriptOf([
    scriptLine(0, 'ELIZABETH', first),
    scriptLine(1, 'ELIZABETH', second),
  ]);
  final ids = [for (final line in script.lines) line.id];

  testWidgets('leaving mid-line does not disable capture afterwards', (
    tester,
  ) async {
    await app.open(tester, script, character: 'ELIZABETH');
    expect(app.speech.openPath, isNotNull);
    await app.tap(tester, 'Leave rehearsal');
    await app.settle(tester);
    expect(find.text('HUB'), findsOneWidget);
    expect(app.speech.openPath, isNull);
    expect(app.filesIn('.'), isEmpty, reason: 'the unfinished take is gone');

    await app.open(tester, script, character: 'ELIZABETH');
    expect(app.speech.openPath, isNotNull);
    expect(app.speech.refused, isEmpty);
    await app.close(tester);
  });

  testWidgets('jump back and pause never mix two attempts', (tester) async {
    await app.open(tester, script, character: 'ELIZABETH');
    await app.speech.say(tester, first);
    await app.settle(tester, const Duration(seconds: 2));
    expect(app.lineIndex, 1);

    await app.speech.say(tester, 'second speech'); // fluffs it ...
    await app.tap(tester, 'Back 3'); // ... and goes back
    await app.settle(tester);
    expect(app.lineIndex, 0);
    await app.speech.say(tester, first);
    await app.settle(tester, const Duration(seconds: 2));

    await app.speech.say(tester, 'second'); // interrupted
    await app.tap(tester, 'Pause');
    await app.settle(tester);
    expect(app.speech.openPath, isNull);
    await app.tap(tester, 'Resume');
    await app.settle(tester);
    await app.speech.say(tester, second);
    await app.settle(tester, const Duration(seconds: 3));

    expect(app.state, RehearsalState.sceneComplete);
    expect(app.speech.refused, isEmpty);
    await tester.tap(find.text('Save 2 lines'));
    await app.settle(tester);
    expect([app.savedWords(ids[0]), app.savedWords(ids[1])], [first, second]);
    expect(app.filesIn('.'), isEmpty, reason: 'nothing left in temp');
    await app.close(tester);
  });

  testWidgets('a slow finalize cannot replace a newer take', (tester) async {
    app.speech.finishing = const Duration(milliseconds: 3500);
    await app.open(tester, script, character: 'ELIZABETH');
    await app.speech.say(tester, '$first old');
    await app.settle(tester, const Duration(milliseconds: 900));
    expect(app.lineIndex, 1);
    app.speech.finishing = Duration.zero;
    await app.tap(tester, 'Back 3');
    await app.settle(tester, const Duration(milliseconds: 500));
    await app.speech.say(tester, '$first new');
    await app.settle(tester, const Duration(seconds: 2));
    await app.speech.say(tester, second);
    await app.settle(tester, const Duration(seconds: 3));
    await tester.tap(find.text('Save 2 lines'));
    await app.settle(tester);
    expect(app.savedWords(ids[0]), '$first new');
    await app.close(tester);
  });

  testWidgets('a score from the last line does not carry over (R17)', (
    tester,
  ) async {
    await app.open(tester, script, character: 'ELIZABETH');
    await app.speech.say(tester, first);
    await app.settle(tester, const Duration(milliseconds: 700));
    expect(app.lineIndex, 1);
    // A breath, then quiet: speech was heard, but not the line.
    for (var i = 0; i < 5; i++) {
      await app.speech.level(tester, 0.2);
    }
    // How long it has been quiet is measured on the real clock.
    for (var i = 0; i < 24; i++) {
      await app.speech.level(tester, 0);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
    }
    await app.settle(tester, const Duration(milliseconds: 200));
    expect(app.lineIndex, 1);
    expect(app.state, RehearsalState.listeningForMe);
    await app.close(tester);
  });

  testWidgets('a recording the phone dropped is reported, not saved', (
    tester,
  ) async {
    const notice =
        "This line isn't being recorded. Rehearsal still follows your words.";
    await app.open(tester, script, character: 'ELIZABETH');
    await app.speech.loseRecording(tester, sessionId: -1); // an older line's
    expect(find.text(notice), findsNothing);

    await app.speech.say(tester, 'first line');
    await app.speech.loseRecording(tester);
    expect(find.text(notice), findsOneWidget);
    await app.speech.say(tester, first);
    await app.settle(tester, const Duration(seconds: 2));
    expect(app.lineIndex, 1, reason: 'still follows the words');
    expect(find.text(notice), findsNothing);
    expect(app.speech.openPath, isNotNull, reason: 'the next line records');

    await app.speech.say(tester, second);
    await app.settle(tester, const Duration(seconds: 3));
    await tester.tap(find.text('Save 1 line'));
    await app.settle(tester);
    expect(app.savedWords(ids[0]), isNull);
    expect(app.savedWords(ids[1]), second);
    await app.close(tester);
  });

  testWidgets('X with a take asks first, then saves it', (tester) async {
    await app.open(tester, script, character: 'ELIZABETH');
    await app.speech.say(tester, first);
    await app.settle(tester, const Duration(seconds: 2));

    await app.tap(tester, 'Leave rehearsal');
    await app.settle(tester);
    await tester.tap(find.text('Stay here'));
    await app.settle(tester);
    expect(find.text('HUB'), findsNothing);
    expect(app.state, RehearsalState.paused);

    // The system back gesture asks as well.
    await tester.binding.handlePopRoute();
    await app.settle(tester);
    await tester.tap(find.text('Save 1 line'));
    await app.settle(tester);
    expect(find.text('HUB'), findsOneWidget);
    expect(app.savedWords(ids[0]), first);

    final rows = await tester.runAsync(
      () => app.read(productionRepositoryProvider).getRecordings('production'),
    );
    expect(rows!.keys, [ids[0]]);
    await app.close(tester);
  });

  testWidgets('a recording that cannot be finished is reported', (
    tester,
  ) async {
    await app.open(tester, script, character: 'ELIZABETH');
    app.speech.failsFinishing = true;
    await app.speech.say(tester, first);
    await app.settle(tester, const Duration(seconds: 1));
    expect(app.lineIndex, 1);
    expect(
      find.text("Your last line couldn't be recorded. Go back to redo it."),
      findsOneWidget,
    );
    app.speech.failsFinishing = false;
    await app.speech.say(tester, second);
    await app.settle(tester, const Duration(seconds: 3));
    await tester.tap(find.text('Save 1 line'));
    await app.settle(tester);
    expect(app.savedWords(ids[1]), second);
    await app.close(tester);
  });

  // `stop` ends an open recording on both phones. Unless it is discarded
  // first, its file stays behind.
  group('an unfinished recording leaves no file', () {
    for (final recordOnly in [false, true]) {
      final phone = recordOnly ? 'Android' : 'iPhone';
      for (final how in ['Pause', 'Line?', 'Leave rehearsal', 'back']) {
        testWidgets('$phone: $how', (tester) async {
          RehearsalScreen.debugRecordOnlyCapture = recordOnly;
          app.speech.stopClosesRecording = true;
          await app.open(tester, script, character: 'ELIZABETH');
          await app.settle(tester);
          expect(app.speech.openPath, isNotNull);
          await app.speech.say(tester, 'first');
          if (how == 'back') {
            // Without passing through the screen's own way out.
            GoRouter.of(
              tester.element(find.byType(RehearsalScreen)),
            ).go('/hub');
          } else {
            await app.tap(tester, how);
          }
          // Closing takes a moment; "Line?" listens again once it is read out.
          await app.settle(
            tester,
            Duration(milliseconds: how == 'back' ? 700 : 200),
          );
          expect(app.speech.openPath, isNull);
          expect(app.filesIn('.'), isEmpty);
          await app.close(tester);
        });
      }
    }
  });
}
