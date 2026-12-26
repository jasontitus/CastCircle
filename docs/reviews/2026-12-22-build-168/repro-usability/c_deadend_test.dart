import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/data/models/rehearsal_models.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'harness.dart';

String snack(WidgetTester t) => t
    .widgetList<Text>(find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)))
    .map((w) => w.data).join(' | ');

void main() {
  testWidgets('own line without speech recognition is a dead end', (t) async {
    final script = demoScript();
    final ux = await pumpApp(t, production: prod(), script: script, character: 'HAMLET');
    ux.router.push('/production');
    await ux.settle();
    ux.container.read(selectedSceneProvider.notifier).state = script.scenes[1];
    ux.container.read(rehearsalModeProvider.notifier).state = RehearsalMode.cuePractice;
    ux.router.push('/rehearsal');
    int idx() => ux.container.read(currentLineIndexProvider);
    RehearsalState st() => ux.container.read(rehearsalStateProvider);
    var last = '';
    for (var i = 0; i < 600; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 100));
      final s = 'idx=${idx()} ${st().name} snack=${snack(t)}';
      if (s != last) debugPrint('RESULT t=${i * 100}ms $s');
      last = s;
      if (idx() == 1 && snack(t).contains('forward arrow')) break;
    }
    await ux.settle(3);
    await ux.shot('reh_deadend');
    for (final label in ['Speak', 'Speak', 'Pause', 'Next', 'Next', 'Resume', 'Speak']) {
      final f = find.text(label);
      if (f.evaluate().isEmpty) { debugPrint('RESULT no "$label" button; state=${st().name}'); continue; }
      await t.tap(f, warnIfMissed: false);
      for (var i = 0; i < 80; i++) { await t.pump(const Duration(milliseconds: 100)); }
      debugPrint('RESULT tapped "$label" -> idx=${idx()} state=${st().name}');
    }
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(6).toList()}');
  });
}
