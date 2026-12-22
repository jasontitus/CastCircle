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
  testWidgets('tablet: drawer item pops the hub', (t) async {
    final ux = await pumpApp(t, size: const Size(800, 1280), production: prod(), script: demoScript(), character: 'HAMLET');
    ux.router.push('/production');
    await ux.settle();
    debugPrint('RESULT tablet before: ${loc(ux)}');
    await ux.shot('tablet_hub');
    await t.tap(find.text('Edit Script'));
    await ux.settle();
    debugPrint('RESULT tablet after tapping Edit Script: ${loc(ux)}');
    await t.tap(find.byIcon(Icons.arrow_back).last);
    await ux.settle();
    debugPrint('RESULT tablet after Back: ${loc(ux)}');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
  });

  testWidgets('phone: same item for comparison', (t) async {
    final ux = await pumpApp(t, production: prod(), script: demoScript(), character: 'HAMLET');
    ux.router.push('/production');
    await ux.settle();
    await t.tap(find.byIcon(Icons.menu));
    await ux.settle();
    await t.tap(find.text('Edit Script'));
    await ux.settle();
    debugPrint('RESULT phone after tapping Edit Script: ${loc(ux)}');
    await done(ux);
  });

  testWidgets('guest opens invite then signs in', (t) async {
    final ux = await pumpApp(t, prefs: {'auth_skipped': true});
    ux.container.read(pendingJoinProvider.notifier).state =
        const PendingJoin(code: 'ABC234', characterName: 'OPHELIA');
    ux.router.push('/join'); // what app.dart does for a passed auth gate
    await ux.settle();
    debugPrint('RESULT guest join: pending=${ux.container.read(pendingJoinProvider)} fields=${t.widgetList<EditableText>(find.byType(EditableText)).map((e) => e.controller.text).toList()} snackOrErr=${t.widgetList<Text>(find.byType(Text)).map((w) => w.data).where((s) => (s ?? '').length > 25).toList()}');
    await ux.shot('guest_join');
    await t.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await ux.settle();
    debugPrint('RESULT at auth: ${loc(ux)} pending=${ux.container.read(pendingJoinProvider)}');
    await ux.shot('auth_after_invite');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
  });

  testWidgets('no character chosen, Read mode', (t) async {
    final script = demoScript();
    final ux = await pumpApp(t, production: prod(), script: script);
    ux.router.push('/production');
    await ux.settle();
    await ux.shot('hub_nochar');
    await t.tap(find.text('ACT III, Scene 1'));
    await ux.settle();
    var sawMine = false;
    for (var i = 0; i < 700; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 1)));
      await t.pump(const Duration(milliseconds: 100));
      if (ux.container.read(rehearsalStateProvider).name == 'listeningForMe') sawMine = true;
      if (find.text('Scene Complete!').evaluate().isNotEmpty) break;
    }
    debugPrint('RESULT nochar mode=${ux.container.read(rehearsalModeProvider).name} everMyTurn=$sawMine texts=${t.widgetList<Text>(find.byType(Text)).map((w) => w.data).toList().take(20)}');
    await ux.shot('nochar_complete');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
  });

  testWidgets('tablet editor lacks tools', (t) async {
    final script = demoScript();
    for (final sz in [const Size(800, 1280)]) {
      final ux = await pumpApp(t, size: sz, production: prod(), script: script);
      ux.router.push('/editor');
      await ux.settle();
      await t.tap(find.text('Barnardo?'));
      await ux.settle();
      debugPrint('RESULT editor ${sz.width}: split=${find.byTooltip('Split line').evaluate().length} delete=${find.byTooltip('Delete line').evaluate().length} type=${find.byTooltip('Change line type').evaluate().length} charDropdown=${find.byType(DropdownButtonFormField<String>).evaluate().length} save=${find.widgetWithText(FilledButton, 'Save').evaluate().length}');
      await t.tap(find.byTooltip('Reorder lines'));
      await ux.settle();
      debugPrint('RESULT editor ${sz.width}: reorder banner=${find.text('Long press and drag to reorder').evaluate().length} reorderableList=${find.byType(ReorderableListView).evaluate().length} handles=${find.byIcon(Icons.drag_handle).evaluate().length}');
      await ux.shot('editor_wide_${sz.width.toInt()}');
      await done(ux);
      debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
    }
  });

  testWidgets('editor sheet: delete has no undo; stage directions untappable', (t) async {
    final script = demoScript();
    final ux = await pumpApp(t, production: prod(), script: script);
    ux.router.push('/editor');
    await ux.settle();
    int n() => ux.container.read(currentScriptProvider)!.lines.length;
    final before = n();
    await t.tap(find.text('Barnardo?'));
    await ux.settle();
    await ux.shot('editor_sheet');
    await t.tap(find.byTooltip('Delete line'));
    await ux.settle();
    debugPrint('RESULT delete: $before -> ${n()} dialog=${find.byType(AlertDialog).evaluate().length} snack=${find.byType(SnackBar).evaluate().length} undo=${find.text('Undo').evaluate().length}');
    // change type to stage direction then try to reopen
    await t.tap(find.text('Long live the King!'));
    await ux.settle();
    await t.tap(find.byTooltip('Change line type'));
    await ux.settle();
    await t.tap(find.text('Stage Direction'));
    await ux.settle();
    final l = ux.container.read(currentScriptProvider)!.lines.firstWhere((l) => l.text == 'Long live the King!');
    debugPrint('RESULT type now ${l.lineType} char="${l.character}"');
    await t.tap(find.text('Long live the King!'), warnIfMissed: false);
    await ux.settle();
    debugPrint('RESULT reopen stage direction: sheet=${find.textContaining('Edit Line').evaluate().length}');
    await ux.shot('editor_stage_dir');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
  });

  testWidgets('cast: X on a joined actor', (t) async {
    final ux = await pumpApp(t, production: prod(code: 'ABC234'), script: demoScript());
    ux.router.push('/cast');
    await ux.settle();
    await ux.container.read(castMembersProvider.notifier).save(CastMemberModel(
        id: 'm1', productionId: 'p1', userId: 'u1', characterName: 'BARNARDO', displayName: 'Sample Actor',
        role: CastRole.primary, invitedAt: DateTime(2026), joinedAt: DateTime(2026)));
    await ux.settle();
    await ux.shot('cast_joined');
    final x = find.descendant(of: find.byType(Card).first, matching: find.byIcon(Icons.close));
    final btn = find.ancestor(of: x, matching: find.byType(IconButton));
    debugPrint('RESULT cast X size=${t.getSize(btn.first)} tooltip=${t.widget<IconButton>(btn.first).tooltip}');
    await t.tap(x);
    await ux.settle();
    debugPrint('RESULT cast after X: dialog=${find.byType(AlertDialog).evaluate().length} members=${ux.container.read(castMembersProvider).length} snack=${find.byType(SnackBar).evaluate().length}');
    await done(ux);
    debugPrint('RESULT errs ${ux.errors.toSet().take(4).toList()}');
  });
}
