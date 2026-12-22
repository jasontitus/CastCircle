import 'package:castcircle/app.dart';
import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:castcircle/features/rehearsal/rehearsal_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'harness.dart';

String loc(Ux ux) => ux.router.routerDelegate.currentConfiguration.matches.map((m) => m.matchedLocation).join(' > ');
void log(String s) => debugPrint('RESULT ' + s);

void main() {
  testWidgets('tablet: hub is only page (after joining)', (t) async {
    final ux = await pumpApp(t, size: const Size(800, 1280), production: prod(), script: demoScript(), character: 'HAMLET');
    ux.router.go('/production');
    await ux.settle();
    debugPrint('RESULT only-page before: ${loc(ux)}');
    await t.tap(find.text('Manage Cast'));
    await ux.settle();
    debugPrint('RESULT only-page after Manage Cast: matches="${loc(ux)}" scaffolds=${find.byType(Scaffold).evaluate().length}');
    await ux.shot('tablet_only_after');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(6).toList()}');
  });

  testWidgets('hub as only page on phone: X / back', (t) async {
    final ux = await pumpApp(t, production: prod(), script: demoScript(), character: 'HAMLET');
    ux.router.go('/production');
    await ux.settle();
    await t.tap(find.byIcon(Icons.close).first);
    await ux.settle();
    debugPrint('RESULT phone only-page close -> ${loc(ux)}');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(6).toList()}');
  });

  testWidgets('join as only page: back arrow', (t) async {
    final ux = await pumpApp(t);
    ux.router.go('/join');
    await ux.settle();
    await t.tap(find.byIcon(Icons.arrow_back));
    await ux.settle();
    debugPrint('RESULT join only page, after back arrow: ${loc(ux)}');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
  });

}
