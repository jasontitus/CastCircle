import 'package:castcircle/features/rehearsal/rehearsal_controls.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/rehearsal_harness.dart';

void main() {
  setUpAll(() async {
    await RehearsalHarness.warmUp();
    await RehearsalHarness.loadFonts();
  });

  late RehearsalHarness app;
  setUp(() async => app = await RehearsalHarness.create());

  final script = scriptOf([
    scriptLine(0, 'BERNARDO', 'Who is there in the dark?'),
    scriptLine(1, 'FRANCISCO', 'Nay answer me, stand and unfold yourself.'),
    scriptLine(2, 'BERNARDO', 'Long live the king.'),
    scriptLine(3, 'FRANCISCO', 'You come most carefully upon your hour.'),
  ]);

  void expectNothingOverflowed(WidgetTester tester, String where) =>
      expect(tester.takeException(), isNull, reason: where);

  for (final (name, size, scale) in [
    ('a small phone', const Size(320, 568), 1.0),
    ('a small phone, large text', const Size(320, 568), 2.0),
    ('a phone', const Size(390, 844), 1.0),
    ('a phone, large text', const Size(390, 844), 2.0),
    ('landscape', const Size(740, 360), 1.0),
    ('landscape, large text', const Size(740, 360), 2.0),
  ]) {
    testWidgets('everything fits on $name', (tester) async {
      app.speech.allowed = false; // brings up the strip as well
      await app.open(
        tester,
        script,
        character: 'FRANCISCO',
        mode: RehearsalMode.cuePractice,
        hideMyLines: true,
        size: size,
        textScale: scale,
      );
      expectNothingOverflowed(tester, 'playing');
      await app.settle(tester, const Duration(seconds: 6));
      expect(find.byType(RehearsalNoticeStrip), findsOneWidget);
      expectNothingOverflowed(tester, 'own line');
      for (final label in ['Restart', 'Back 2', 'Next line', 'Line?']) {
        final button = tester.getRect(
          find.widgetWithText(RehearsalControlButton, label),
        );
        expect(
          Rect.fromLTWH(0, 0, size.width, size.height).contains(button.center),
          isTrue,
          reason: '$label is on screen',
        );
      }
      await app.tap(tester, 'Pause');
      await app.settle(tester, const Duration(milliseconds: 200));
      expectNothingOverflowed(tester, 'paused');

      await app.tap(tester, 'Text size and speed');
      await app.settle(tester, const Duration(milliseconds: 500));
      expect(find.text('Fast'), findsOneWidget);
      expectNothingOverflowed(tester, 'options');
      await tester.binding.handlePopRoute();
      await app.settle(tester, const Duration(milliseconds: 500));

      await app.tap(tester, 'Next');
      await app.settle(tester, const Duration(seconds: 2));
      await app.tap(tester, 'Next line');
      await app.settle(tester, const Duration(seconds: 1));
      expect(app.state, RehearsalState.sceneComplete);
      expectNothingOverflowed(tester, 'summary');
      await app.close(tester);
    });
  }

  testWidgets('controls are labelled buttons of a usable size', (tester) async {
    final semantics = tester.ensureSemantics();
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    expect(app.state, RehearsalState.listeningForMe);

    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

    for (final label in ['Restart', 'Back 3', 'Skip', 'Line?', 'Pause']) {
      expect(
        tester.getSemantics(find.widgetWithText(RehearsalControlButton, label)),
        isSemantics(label: label, isButton: true, hasTapAction: true),
        reason: label,
      );
    }
    semantics.dispose();
    await app.close(tester);
  });

  testWidgets('text in the bars can be read', (tester) async {
    final semantics = tester.ensureSemantics();
    await app.open(tester, script, character: 'FRANCISCO');
    await app.settle(tester, const Duration(seconds: 1));
    for (final bar in [RehearsalTopBar, RehearsalControlBar]) {
      await expectLater(
        tester,
        meetsGuideline(
          CustomMinimumContrastGuideline(
            finder: find.descendant(
              of: find.byType(bar),
              matching: find.byType(Text),
            ),
          ),
        ),
      );
    }
    semantics.dispose();
    await app.close(tester);
  });

  testWidgets("only the actor's own turn is announced", (tester) async {
    final semantics = tester.ensureSemantics();
    bool announced(String label) => tester
        .getSemantics(
          find.descendant(
            of: find.byType(TurnChip),
            matching: find.text(label),
          ),
        )
        .getSemanticsData()
        .flagsCollection
        .isLiveRegion;

    app.voiceTakes = const Duration(seconds: 3);
    await app.open(tester, script, character: 'FRANCISCO');
    expect(announced('Playing'), isFalse);
    await app.settle(tester, const Duration(seconds: 4));
    expect(announced('Listening'), isTrue);
    semantics.dispose();
    await app.close(tester);
  });
}
