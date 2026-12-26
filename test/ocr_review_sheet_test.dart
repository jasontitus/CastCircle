import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/features/script_import/ocr_review_screen.dart';

ScriptLine _line(String id, String text, int page) => ScriptLine(
  id: id,
  act: 'ACT I',
  scene: 'Scene 1',
  lineNumber: 0,
  orderIndex: int.parse(id),
  character: 'DARCY',
  text: text,
  lineType: LineType.dialogue,
  reviewStatus: OcrReviewStatus.review,
  sourcePage: page,
  sourceLineOnPage: 1,
);

void main() {
  /// Field crash (iOS, build 142): tapping Remove in the page-viewer sheet
  /// killed the app. These drive the real widget so the sheet's
  /// index/teardown handling is exercised, including removing the LAST
  /// remaining flagged line (which pops the sheet).
  Future<void> openSheet(WidgetTester tester, List<ScriptLine> lines) async {
    // Phone width: the single-pane layout with the modal sheet, which is
    // what the field crash was reported on (portrait phone).
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 3.0; // 400 x 800 logical
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: OcrReviewScreen(lines: lines, pdfPath: '/tmp/does-not-exist.pdf'),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('View page').first);
    // Fixed pumps, not pumpAndSettle: the page viewer shows an
    // indeterminate progress indicator that never settles.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('Remove in the page sheet does not crash', (tester) async {
    final lines = [
      _line('1', 'She is tolerable, but not handsome enough', 3),
      _line('2', 'I would not be so fastidious as you are', 4),
      _line('3', 'Which do you mean, and what of him?', 5),
    ];
    await openSheet(tester, lines);
    expect(find.text('Flagged line 1 of 3'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Remove'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Sheet survives and advances to the next flagged line.
    expect(tester.takeException(), isNull);
    expect(find.text('Flagged line 1 of 2'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6)); // drain the toast timer
  });

  testWidgets('Next/Previous step through flagged lines', (tester) async {
    final lines = [
      _line('1', 'She is tolerable, but not handsome enough', 3),
      _line('2', 'I would not be so fastidious as you are', 4),
    ];
    await openSheet(tester, lines);

    await tester.tap(find.widgetWithText(FilledButton, 'Next'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    expect(find.text('Flagged line 2 of 2'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Prev'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Flagged line 1 of 2'), findsOneWidget);
  });

  testWidgets('the sheet text is editable and Looks right keeps the fix', (
    tester,
  ) async {
    final lines = [
      _line('1', 'She is tolerabl, but nut handsom', 3),
      _line('2', 'I would not be so fastidious as you are', 4),
    ];
    await openSheet(tester, lines);

    // Fix the OCR text right in the page sheet...
    await tester.enterText(
      find.byType(TextField).last,
      'She is tolerable, but not handsome',
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, 'Looks right'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(tester.takeException(), isNull);
    // ...and the correction is what got committed.
    await tester.pump(const Duration(seconds: 6));
    expect(find.text('Flagged line 1 of 1'), findsOneWidget);
  });

  testWidgets('"Looks right" clears the flag and advances', (tester) async {
    final lines = [
      _line('1', 'She is tolerable, but not handsome enough', 3),
      _line('2', 'I would not be so fastidious as you are', 4),
    ];
    await openSheet(tester, lines);
    expect(find.text('Flagged line 1 of 2'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Looks right'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(tester.takeException(), isNull);
    // The reviewed line leaves the pending list; the sheet lands on the next.
    expect(find.text('Flagged line 1 of 1'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6)); // drain the toast timer
  });

  testWidgets('"Looks right" on the LAST queued line closes cleanly', (
    tester,
  ) async {
    // Field hang (iOS 147): the app froze on "Looks right" for the final
    // item in the queue — the path where the sheet must close ITSELF
    // because nothing is left to show.
    final lines = [_line('1', 'She is tolerable, but not handsome', 3)];
    await openSheet(tester, lines);
    expect(find.text('Flagged line 1 of 1'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Looks right'));
    // Deliberately pump many frames: a rebuild storm (each build
    // scheduling another post-frame pop) shows up here as a hang.
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(tester.takeException(), isNull);
    expect(find.text('Flagged line 1 of 1'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('removing the last flagged line closes the sheet cleanly', (
    tester,
  ) async {
    final lines = [_line('1', 'She is tolerable, but not handsome', 3)];
    await openSheet(tester, lines);

    await tester.tap(find.widgetWithText(TextButton, 'Remove'));
    // The sheet deliberately keeps the last line's content mounted while it
    // closes (tearing the page viewer out mid-render froze the UI thread on
    // device), so allow for the pop + exit animation.
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(tester.takeException(), isNull);
    expect(find.text('Flagged line 1 of 1'), findsNothing);
    await tester.pump(const Duration(seconds: 6)); // drain the toast timer
  });

  for (final button in ['Looks right', 'Remove']) {
    testWidgets('"$button" on the last line with the keyboard open keeps the '
        'review', (tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => OcrReviewScreen(
                    lines: [_line('1', 'She is tolerabl', 3)],
                    pdfPath: '/tmp/does-not-exist.pdf',
                  ),
                ),
              ),
              child: const Text('Review'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Review'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('View page').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(find.byType(TextField).last, 'She is tolerable');
      tester.view.viewInsets = const FakeViewPadding(bottom: 900);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      await tester.tap(find.widgetWithText(TextButton, button));
      // The keyboard slides away while the sheet does, a rebuild each frame.
      for (var bottom = 900.0; bottom >= 0; bottom -= 60) {
        tester.view.viewInsets = FakeViewPadding(bottom: bottom);
        await tester.pump(const Duration(milliseconds: 16));
      }
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(tester.takeException(), isNull);
      expect(find.text('Flagged line 1 of 1'), findsNothing);
      expect(find.byType(OcrReviewScreen), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
    });
  }

  testWidgets('Undo in the sheet brings the removed line back', (tester) async {
    await openSheet(tester, [
      _line('1', 'She is tolerable, but not handsome enough', 3),
      _line('2', 'I would not be so fastidious as you are', 4),
      _line('3', 'Which do you mean, and what of him?', 5),
    ]);
    await tester.tap(find.widgetWithText(FilledButton, 'Next'));
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, 'Remove'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Flagged line 2 of 2'), findsOneWidget);

    // The message at the bottom of the screen is behind the sheet.
    await tester.tap(find.widgetWithText(TextButton, 'Undo').hitTestable());
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Flagged line 2 of 3'), findsOneWidget);
    expect(find.text('Source page 4 — DARCY'), findsOneWidget);
    expect(find.text('Undo'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('Undo brings a line back into the reviewed script', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final lines = [
      _line('1', 'She is tolerable, but not handsome enough', 3),
      _line('2', 'I would not be so fastidious as you are', 4),
      _line(
        '3',
        'Notes',
        4,
      ).copyWith(reviewStatus: OcrReviewStatus.likelyNotScript),
      _line(
        '4',
        'More notes',
        4,
      ).copyWith(reviewStatus: OcrReviewStatus.likelyNotScript),
    ];
    OcrReviewResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push(
              MaterialPageRoute<OcrReviewResult>(
                builder: (_) => OcrReviewScreen(lines: lines),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Remove line').first);
    await tester.pumpAndSettle();
    expect(find.text('Remove line'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Remove line'), findsNWidgets(2));

    await tester.tap(find.text('Likely not script (notes/handwriting)'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove this line').first);
    await tester.pumpAndSettle();
    expect(find.text('Remove these (1)'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Remove these (2)'), findsOneWidget);

    // Not undone: stays removed, and the offer ends with the screen.
    await tester.tap(find.byTooltip('Remove this line').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(result!.lines.map((l) => l.id), ['1', '2', '4']);
    expect(find.text('Undo'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('an emptied line is taken out', (tester) async {
    OcrReviewResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push(
              MaterialPageRoute<OcrReviewResult>(
                builder: (_) => OcrReviewScreen(
                  lines: [
                    _line('1', 'smudge', 3),
                    _line('2', 'stain', 3),
                    _line('3', 'A real line', 4),
                  ],
                ),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '');
    await tester.tap(find.widgetWithText(FilledButton, 'Save').first);
    await tester.pumpAndSettle();
    expect(find.text('Line removed'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('smudge'), findsOneWidget);

    // Save takes it out. Done with an empty field keeps the line as it was.
    await tester.enterText(find.byType(TextField).first, '');
    await tester.tap(find.widgetWithText(FilledButton, 'Save').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, ' ');
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(result!.lines.map((l) => l.text), ['stain', 'A real line']);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('Undo of an emptied line shows it in the page sheet again', (
    tester,
  ) async {
    await openSheet(tester, [
      _line('1', 'smudge', 3),
      _line('2', 'A real line', 4),
    ]);
    await tester.enterText(find.byType(TextField).last, '');
    await tester.tap(find.widgetWithText(TextButton, 'Looks right'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Flagged line 1 of 1'), findsOneWidget);
    tester
        .widget<TextButton>(find.widgetWithText(TextButton, 'Undo').last)
        .onPressed!();
    await tester.pump();
    expect(find.text('Flagged line 1 of 2'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      'smudge',
    );
    await tester.pump(const Duration(seconds: 6));
  });
}
