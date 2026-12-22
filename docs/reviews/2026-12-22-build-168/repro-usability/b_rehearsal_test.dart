import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/data/models/rehearsal_models.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'harness.dart';

List<String> texts(WidgetTester t) => t
    .widgetList<Text>(find.byType(Text))
    .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
    .where((s) => s.length < 90)
    .toList();

void main() {
  Future<Ux> open(WidgetTester t, RehearsalMode mode,
      {Size size = const Size(390, 844), double scale = 1, String? character = 'HAMLET', bool blind = false, int scene = 1}) async {
    final script = demoScript();
    final ux = await pumpApp(t, size: size, scale: scale, production: prod(), script: script, character: character);
    ux.router.push('/production');
    await ux.settle();
    ux.container.read(rehearsalModeProvider.notifier).state = mode;
    ux.container.read(hideMyLinesProvider.notifier).state = blind;
    ux.container.read(selectedSceneProvider.notifier).state = script.scenes[scene];
    ux.router.push('/rehearsal');
    await ux.settle(10);
    return ux;
  }

  testWidgets('own line without STT is a dead end', (t) async {
    final ux = await open(t, RehearsalMode.cuePractice);
    int idx() => ux.container.read(currentLineIndexProvider);
    RehearsalState st() => ux.container.read(rehearsalStateProvider);
    for (var i = 0; i < 400; i++) {
      await t.pump(const Duration(milliseconds: 250));
      if (find.text('Speak').evaluate().isNotEmpty) break;
    }
    debugPrint('RESULT start idx=${idx()} state=${st()} ${texts(t).reversed.take(9).toList()}');
    await ux.shot('reh_deadend_a');
    final before = idx();
    for (final label in ['Speak', 'Speak', 'Speak', 'Speak']) {
      final f = find.text(label);
      if (f.evaluate().isEmpty) { debugPrint('RESULT no $label; ${texts(t).reversed.take(8).toList()}'); continue; }
      await t.tap(f, warnIfMissed: false);
      await ux.settle(3);
      final snack = find.byType(SnackBar).evaluate().isNotEmpty;
      debugPrint('RESULT tapped $label idx=${idx()} state=${st()} snack=$snack ${snack ? t.widgetList<Text>(find.descendant(of: find.byType(SnackBar), matching: find.byType(Text))).map((w) => w.data).toList() : ''}');
    }
    await ux.shot('reh_deadend_b');
    for (var i = 0; i < 40; i++) { await t.pump(const Duration(seconds: 1)); }
    debugPrint('RESULT after 40s idx moved: ${idx() - before} state=${st()}');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(6).toList()}');
  });

  testWidgets('paused: Next does nothing', (t) async {
    final ux = await open(t, RehearsalMode.readthrough);
    int idx() => ux.container.read(currentLineIndexProvider);
    ux.container.read(rehearsalStateProvider.notifier).state = RehearsalState.paused;
    await ux.settle(3);
    debugPrint('RESULT paused labels ${texts(t).reversed.take(8).toList()}');
    await ux.shot('reh_paused');
    final b = idx();
    final next = find.text('Next');
    debugPrint('RESULT Next shown: ${next.evaluate().length}');
    if (next.evaluate().isNotEmpty) {
      for (var i = 0; i < 3; i++) { await t.tap(next); await ux.settle(4); }
    }
    debugPrint('RESULT paused->Next x3 idx $b -> ${idx()} state=${ux.container.read(rehearsalStateProvider)}');
    await done(ux);
  });

  for (final m in RehearsalMode.values) {
    testWidgets('completion $m', (t) async {
      final ux = await open(t, m);
      ux.container.read(currentLineIndexProvider.notifier).state = 500;
      await ux.settle(4);
      debugPrint('RESULT completion $m: ${texts(t)}');
      await ux.shot('complete_${m.name}');
      await done(ux);
    });
  }
  testWidgets('layouts', (t) async {
    for (final e in {'small': (const Size(320, 568), 1.0), 'phone': (const Size(390, 844), 1.0), 'phone2x': (const Size(390, 844), 2.0), 'land': (const Size(740, 360), 1.0)}.entries) {
      for (final blind in [false, true]) {
        final ux = await open(t, RehearsalMode.cuePractice, size: e.value.$1, scale: e.value.$2, blind: blind);
        await ux.shot('reh_${e.key}${blind ? '_blind' : ''}');
        await done(ux);
        debugPrint('RENDER reh ${e.key} blind=$blind ${ux.errors.toSet().toList()}');
      }
    }
  });
}
