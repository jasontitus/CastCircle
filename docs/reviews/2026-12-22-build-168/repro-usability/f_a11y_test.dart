import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'harness.dart';

Future<void> check(WidgetTester t, String name) async {
  for (final g in {
    'tap48': androidTapTargetGuideline,
    'label': labeledTapTargetGuideline,
    'contrast': textContrastGuideline,
  }.entries) {
    final r = await g.value.evaluate(t);
    final lines = (r.reason ?? '').split('\n').where((l) => l.contains('expected') || l.contains('Expected') || l.contains('SemanticsNode')).toList();
    debugPrint('RESULT $name ${g.key}: ${r.passed ? 'PASS' : 'FAIL x${lines.length}'}');
    if (!r.passed) for (final l in lines.take(14)) debugPrint('RESULT     ${l.trim().replaceAll(RegExp(r'SemanticsNode#\d+\(Rect'), 'node(Rect').characters.take(300)}');
  }
}

void dump(WidgetTester t, String name) {
  final out = <String>[];
  void walk(SemanticsNode n) {
    final d = n.getSemanticsData();
    if (d.hasAction(SemanticsAction.tap)) {
      out.add('"${d.label.replaceAll('\n', ' ').characters.take(50)}" tip="${d.tooltip}" button=${d.flagsCollection.isButton} ${n.rect.size.width.toInt()}x${n.rect.size.height.toInt()}');
    }
    n.visitChildren((c) { walk(c); return true; });
  }
  walk(t.binding.rootPipelineOwner.semanticsOwner?.rootSemanticsNode ?? t.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
  for (final l in out) debugPrint('RESULT   $name tappable: $l');
}

void main() {
  for (final r in ['/', '/production', '/rehearsal', '/recording-studio', '/cast', '/auth', '/settings', '/import']) {
    testWidgets('a11y $r', (t) async {
      final h = t.ensureSemantics();
      final script = demoScript();
      final ux = await pumpApp(t, authed: r != '/auth', production: prod(code: 'ABC234'), script: script, character: 'HAMLET');
      ux.container.read(selectedSceneProvider.notifier).state = script.scenes[0];
      // OPHELIA has short lines, so the studio does not overflow here.
      ux.container.read(recordingCharacterProvider.notifier).state = 'BARNARDO';
      if (r == '/') {
        await ux.container.read(productionsProvider.notifier).add(prod(id: 'x'));
      } else if (r != '/auth') {
        ux.router.push(r);
      }
      await ux.settle(10);
      await check(t, r);
      if (r == '/rehearsal' || r == '/recording-studio') dump(t, r);
      if (r == '/recording-studio') await ux.shot('studio_short');
      h.dispose();
      await done(ux);
    }, semanticsEnabled: false);
  }
}
