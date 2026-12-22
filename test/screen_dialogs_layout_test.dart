import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/features/script_editor/cloud_sync_dialog.dart';
import 'package:castcircle/features/script_editor/script_sync_issue_dialog.dart';
import 'package:castcircle/features/script_editor/validation_panel.dart';
import 'package:castcircle/features/script_import/ocr_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_harness.dart';

ScriptLine _line(int i, {OcrReviewStatus status = OcrReviewStatus.ok}) =>
    ScriptLine(
      id: 'l$i',
      act: 'ACT I',
      scene: 'Scene 1',
      lineNumber: i,
      orderIndex: i,
      character: 'SECOND GRAVEDIGGER',
      text: 'Line $i, which is long enough to need more than a single row.',
      lineType: LineType.dialogue,
      reviewStatus: status,
      sourcePage: 1,
      sourceLineOnPage: i,
    );

/// Every size with its dialogs, which open over a plain page.
void main() {
  final lines = [for (var i = 0; i < 12; i++) _line(i)];
  final cloud = [
    lines.first.copyWith(text: 'Another text'),
    ...lines.skip(3),
    _line(20),
  ];

  final dialogs = <String, void Function(BuildContext)>{
    'the shared script': (context) => showCloudSyncDialog(
      context: context,
      localLines: lines,
      cloudLines: cloud,
    ),
    'two versions': (context) => showDialog<void>(
      context: context,
      builder: (_) => ScriptSyncIssueDialog(
        issue: ScriptConflictIssue(
          productionId: 'p1',
          title: 'Hamlet',
          localLines: lines,
          cloud: CloudScript(revision: null, lines: cloud, scenes: const []),
        ),
      ),
    ),
    'script checks': (context) => showValidationPanel(context, demoScript()),
    'the scan review': (context) => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => OcrReviewScreen(
          pdfPath: '/nowhere.pdf',
          lines: [
            for (final (i, line) in lines.indexed)
              line.copyWith(
                reviewStatus: i.isEven
                    ? OcrReviewStatus.review
                    : OcrReviewStatus.likelyNotScript,
              ),
          ],
        ),
      ),
    ),
  };

  for (final MapEntry(key: name, value: open) in dialogs.entries) {
    for (final layout in [
      ...layouts.entries,
      const MapEntry('small tablet', (Size(744, 1133), 1.0)),
    ]) {
      testWidgets('$name fits: ${layout.key}', (t) async {
        t.view.physicalSize = layout.value.$1;
        t.view.devicePixelRatio = 1;
        t.platformDispatcher.textScaleFactorTestValue = layout.value.$2;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearAllTestValues);
        await loadAppFonts();
        await t.pumpWidget(
          MaterialApp(
            theme: ThemeData(fontFamily: 'Roboto'),
            home: const Scaffold(),
          ),
        );
        open(t.element(find.byType(Scaffold)));
        for (var i = 0; i < 6; i++) {
          await t.pump(const Duration(milliseconds: 120));
        }
        expect(t.takeException(), isNull);
        final viewPage = find.text('View page');
        if (viewPage.evaluate().isNotEmpty) {
          await t.ensureVisible(viewPage.first);
          await t.pump();
          await t.tap(viewPage.first);
          for (var i = 0; i < 6; i++) {
            await t.pump(const Duration(milliseconds: 120));
          }
          expect(find.text('Looks right'), findsOneWidget);
          expect(t.takeException(), isNull);
        }
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 1));
      });
    }
  }
}
