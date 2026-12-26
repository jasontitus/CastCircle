import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/features/script_editor/line_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_harness.dart';

/// Editing at the edge of a scene, through the editor itself. The rule is in
/// ParsedScript.remapScenes; this checks that the editor's edits obey it.
void main() {
  ScriptLine line(int i, String scene) => ScriptLine(
    id: 'l$i',
    act: 'ACT I',
    scene: scene,
    lineNumber: i,
    orderIndex: i,
    character: 'ANNA',
    text: 'Words of line $i',
    lineType: LineType.dialogue,
  );
  ScriptScene scene(int n, int start, int end) => ScriptScene(
    id: 's$n',
    act: 'ACT I',
    sceneName: 'Scene $n',
    location: '',
    description: '',
    startLineIndex: start,
    endLineIndex: end,
    characters: const ['ANNA'],
  );

  Future<AppHarness> openEditor(WidgetTester tester) async {
    final app = await AppHarness.pump(
      tester,
      production: testProduction(),
      script: ParsedScript(
        title: 'Play',
        lines: [
          line(0, 'Scene 1'),
          line(1, 'Scene 1'),
          line(2, 'Scene 2'),
          line(3, 'Scene 2'),
          line(4, 'Scene 3'),
          line(5, 'Scene 3'),
        ],
        characters: const [
          ScriptCharacter(name: 'ANNA', colorIndex: 0, lineCount: 6),
        ],
        scenes: [scene(1, 0, 1), scene(2, 2, 3), scene(3, 4, 5)],
        rawText: '',
      ),
    );
    await app.open('/editor');
    return app;
  }

  List<(int, int)> ranges(AppHarness app) => [
    for (final s in app.script.scenes) (s.startLineIndex, s.endLineIndex),
  ];

  testWidgets('both halves of a split last line stay in the scene', (t) async {
    final app = await openEditor(t);
    await t.tap(find.text('Words of line 1'));
    await app.settle();
    t
        .widget<TextField>(find.widgetWithText(TextField, 'Line text'))
        .controller!
        .selection = const TextSelection.collapsed(
      offset: 5,
    );
    await t.pump();
    await t.tap(find.text('Split at cursor'));
    await app.settle();
    expect(find.byType(LineEditor), findsNothing);
    expect(ranges(app), [(0, 2), (3, 4), (5, 6)]);
    expect(app.script.lines[2].text, 'of line 1');
    expect(app.script.lines[2].scene, 'Scene 1');
    await app.close();
  });

  testWidgets('a line dragged to another scene joins that scene', (t) async {
    final app = await openEditor(t);
    await t.tap(find.byTooltip('Reorder lines'));
    await app.settle();
    final from = t.getCenter(find.text('Words of line 0'));
    final to = t.getCenter(find.text('Words of line 4'));
    final drag = await t.startGesture(from);
    await t.pump(const Duration(milliseconds: 700));
    for (var i = 1; i <= 10; i++) {
      await drag.moveTo(Offset.lerp(from, to + const Offset(0, 12), i / 10)!);
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pump(const Duration(milliseconds: 400));
    await drag.up();
    await app.settle();
    expect(app.script.lines.map((l) => l.id), [
      'l1',
      'l2',
      'l3',
      'l4',
      'l0',
      'l5',
    ]);
    expect(ranges(app), [(0, 0), (1, 2), (3, 5)]);
    expect(app.script.lines[4].scene, 'Scene 3');
    await app.close();
  });
}
