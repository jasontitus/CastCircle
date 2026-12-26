// Android without live matching: only the level says whether anyone spoke.
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/features/rehearsal/rehearsal_settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(RehearsalHarness.warmUp);

  late RehearsalHarness app;
  setUp(() async {
    app = await RehearsalHarness.create();
    RehearsalScreen.debugRecordOnlyCapture = true;
  });
  tearDown(() => RehearsalScreen.debugRecordOnlyCapture = null);

  final script = scriptOf([
    scriptLine(0, 'ANN', 'Good morning to you'),
    scriptLine(1, 'ANN', 'And how are you'),
  ]);

  /// How long it has been quiet is measured on the real clock.
  Future<void> levels(WidgetTester tester, double level, int tenths) async {
    for (var i = 0; i < tenths; i++) {
      await app.speech.level(tester, level);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
    }
  }

  testWidgets('a quiet line ends when the actor stops', (tester) async {
    await app.open(tester, script, character: 'ANN');
    await levels(tester, 0.012, 15);
    expect(app.lineIndex, 0);
    await levels(tester, 0.001, 15);
    expect(app.lineIndex, 1);
    await app.close(tester);
  });

  testWidgets('a take is kept however quiet, but only offered', (tester) async {
    app.container
        .read(quietBehaviorProvider.notifier)
        .choose(QuietBehavior.moveOn);
    await app.open(tester, script, character: 'ANN');
    for (var i = 0; i < 2; i++) {
      await levels(tester, 0.002, 3); // below anything that counts as speech
      await app.settle(tester, const Duration(seconds: 6));
    }
    expect(app.state, RehearsalState.sceneComplete);
    expect(find.text('Also save 2 lines'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget, reason: 'none by default');
    await app.close(tester);
  });

  testWidgets('another page over the rehearsal pauses it', (tester) async {
    await app.open(tester, script, character: 'ANN');
    expect(app.state, RehearsalState.listeningForMe);
    await app.tap(tester, 'Download');
    await app.settle(tester);
    expect(find.text('MODELS'), findsOneWidget);
    expect(app.state, RehearsalState.paused);
    expect(app.speech.openPath, isNull, reason: 'the microphone is closed');
    await app.settle(tester, const Duration(seconds: 20));
    expect(app.lineIndex, 0);

    await tester.pageBack();
    await app.settle(tester);
    await app.tap(tester, 'Resume');
    await app.settle(tester);
    expect(app.state, RehearsalState.listeningForMe);
    expect(app.speech.openPath, isNotNull);
    await app.close(tester);
  });

  testWidgets('a silent attempt does not replace one with a voice', (
    tester,
  ) async {
    app.container
        .read(quietBehaviorProvider.notifier)
        .choose(QuietBehavior.moveOn);
    await app.open(tester, script, character: 'ANN');
    await app.speech.say(tester, 'Good morning');
    await levels(tester, 0.1, 8);
    await levels(tester, 0, 15);
    expect(app.lineIndex, 1);
    await app.tap(tester, 'Back 3');
    await app.settle(tester);
    expect(app.lineIndex, 0);
    await app.settle(tester, const Duration(seconds: 6));
    expect(app.lineIndex, 1);
    await app.settle(tester, const Duration(seconds: 6));
    expect(app.state, RehearsalState.sceneComplete);
    await tester.tap(find.text('Also save 2 lines'));
    await app.settle(tester, const Duration(milliseconds: 200));
    await tester.tap(find.text('Save 2 lines'));
    await app.settle(tester);
    expect(app.savedWords(script.lines[0].id), 'Good morning');
    expect(app.savedWords(script.lines[1].id), isEmpty);
    await app.close(tester);
  });
}
