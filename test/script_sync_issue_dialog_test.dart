import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/features/script_editor/script_sync_issue_dialog.dart';
import 'package:castcircle/main.dart' show rootScaffoldMessengerKey;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_script_server.dart';

void main() {
  final mine = [testLine('a', 'To be'), testLine('b', 'My words')];
  final server = FakeScriptServer()
    ..editElsewhere(
      'p',
      testScript([testLine('a', 'To be'), testLine('b', 'Their words')]),
    );

  Future<ScriptConflictIssue> conflict() async => ScriptConflictIssue(
    productionId: 'p',
    title: 'Hamlet',
    localLines: mine,
    cloud: await server.fetchScript('p'),
  );

  RecordedLinesIssue recorded({bool canRemove = true}) => RecordedLinesIssue(
    productionId: 'p',
    title: 'Hamlet',
    canRemove: canRemove,
    lines: const [
      RecordedLine(
        lineId: 'b',
        character: 'GHOST',
        text: 'Remember me',
        recordedBy: ['Ann', 'Ben'],
      ),
    ],
  );

  Future<void> pumpApp(
    WidgetTester tester, {
    String route = '/home',
    double textScale = 1,
  }) => tester.pumpWidget(
    MaterialApp(
      scaffoldMessengerKey: rootScaffoldMessengerKey,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      onGenerateRoute: (_) => MaterialPageRoute(
        settings: RouteSettings(name: route),
        builder: (_) => const Scaffold(body: Text('screen')),
      ),
    ),
  );

  testWidgets('a conflict shows both versions and what each choice costs', (
    tester,
  ) async {
    await pumpApp(tester);
    final decision = showScriptSyncIssueDialog(await conflict());
    await tester.pumpAndSettle();
    expect(find.textContaining('My words', findRichText: true), findsOneWidget);
    expect(
      find.textContaining('Their words', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('Their changes above are lost'), findsOneWidget);

    await tester.tap(find.text('Keep mine'));
    await tester.pumpAndSettle();
    expect(await decision, ScriptSyncDecision.keepMine);
  });

  testWidgets('recorded lines name the people; removal needs the server', (
    tester,
  ) async {
    await pumpApp(tester);
    var decision = showScriptSyncIssueDialog(recorded());
    await tester.pumpAndSettle();
    expect(find.text('Remember me'), findsOneWidget);
    expect(find.text('Recorded by Ann, Ben'), findsOneWidget);
    await tester.tap(find.text('Remove the line and its recordings'));
    await tester.pumpAndSettle();
    expect(await decision, ScriptSyncDecision.removeLinesAndRecordings);

    decision = showScriptSyncIssueDialog(recorded(canRemove: false));
    await tester.pumpAndSettle();
    expect(find.text('Remove the line and its recordings'), findsNothing);
    await tester.tap(find.text('Decide later'));
    await tester.pumpAndSettle();
    expect(await decision, ScriptSyncDecision.later);
  });

  testWidgets('does not present a part of the lines as all of them', (
    tester,
  ) async {
    await pumpApp(tester);
    final decision = showScriptSyncIssueDialog(
      RecordedLinesIssue(
        productionId: 'p',
        title: 'Hamlet',
        mayBeMore: true,
        lines: [
          for (var i = 0; i < 50; i++)
            RecordedLine(lineId: '$i', character: 'GHOST', text: 'Line $i'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('At least 50 lines you removed are recorded'), findsOne);
    expect(find.text('Remove these lines and their recordings'), findsOne);
    expect(
      find.textContaining('asked about any others next'),
      findsNWidgets(2),
    );
    await tester.tap(find.text('Decide later'));
    await tester.pumpAndSettle();
    expect(await decision, ScriptSyncDecision.later);
  });

  testWidgets('does not interrupt a rehearsal or a take', (tester) async {
    for (final route in ['/rehearsal', '/recording-studio']) {
      await tester.pumpWidget(const SizedBox());
      await pumpApp(tester, route: route);
      expect(showScriptSyncIssueDialog(recorded()), isNull);
    }
  });

  testWidgets('fits a small phone with large text', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpApp(tester, textScale: 2);
    final decision = showScriptSyncIssueDialog(await conflict());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text("Use the cast's version"));
    await tester.tap(find.text("Use the cast's version"));
    await tester.pumpAndSettle();
    expect(await decision, ScriptSyncDecision.useCastVersion);
  });
}
