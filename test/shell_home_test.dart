import 'dart:io';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/models/script_models.dart';
import 'package:castcircle/data/models/script_sync_models.dart';
import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_script_server.dart';
import 'support/shell_harness.dart';

void main() {
  final backend = FakeBackend.instance;
  setUpAll(backend.start);
  setUp(backend.reset);

  Future<void> addProductions(ShellApp app, List<String> titles) async {
    for (final title in titles) {
      await app.container
          .read(productionsProvider.notifier)
          .add(testProduction(id: title, title: title));
    }
    await app.settle();
  }

  testWidgets('the last production scrolls clear of the buttons', (
    tester,
  ) async {
    for (final size in [smallPhone, landscapePhone]) {
      final app = await pumpShell(tester, size: size);
      final titles = [for (var i = 1; i <= 8; i++) 'Show $i'];
      await addProductions(app, titles);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -5000));
      await app.settle();
      final buttons = find.byType(FloatingActionButton);
      final top = [
        for (final button in buttons.evaluate())
          tester.getTopLeft(find.byWidget(button.widget)).dy,
      ].reduce((a, b) => a < b ? a : b);
      final cards = [
        for (final card in find.byType(Card).evaluate())
          tester.getBottomLeft(find.byWidget(card.widget)).dy,
      ].reduce((a, b) => a > b ? a : b);
      expect(cards, lessThanOrEqualTo(top), reason: '$size');
      await app.close();
    }
  });

  testWidgets('the empty screen can be scrolled clear in landscape', (
    tester,
  ) async {
    final app = await pumpShell(tester, size: landscapePhone);
    expect(app.errors, isEmpty);
    expect(find.byType(Scrollable), findsWidgets);
    await app.close();
  });

  testWidgets('the walkthrough does not cover a page opened from an invite', (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      passedAuthGate: false,
      prefs: {'screenshot_mode': false},
    );
    app.container.read(pendingJoinProvider.notifier).state = const PendingJoin(
      code: 'ABC234',
      characterName: 'OPHELIA',
    );
    app.container.read(authGatePassedProvider.notifier).state = true;
    app.router.go('/');
    app.router.push('/join');
    await app.settle(20);
    await app.expectStack('/ > /join');
    await app.close();
  });

  testWidgets('a joined production without a script opens the production', (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await pumpShell(tester);
    await app.container
        .read(productionsProvider.notifier)
        .add(testProduction(id: 'p9', title: 'Joined', organizerId: 'other'));
    await app.settle();
    await app.tap(find.text('Joined'));
    // Importing is the director's job.
    await app.expectStack('/ > /production');
    expect(find.textContaining('hasn\'t added the script'), findsOneWidget);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('deleting a local production does not mention the cast', (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await pumpShell(tester);
    await addProductions(app, ['Solo']);
    backend.calls.clear();
    await app.tap(find.byTooltip('More for Solo'));
    await app.tap(find.textContaining('Delete').last);
    expect(find.textContaining('from this device?'), findsOneWidget);
    expect(find.textContaining('ENTIRE cast'), findsNothing);
    await app.tap(find.widgetWithText(FilledButton, 'Delete'));
    expect(find.text('Deleted "Solo" from this device'), findsOneWidget);
    expect(app.container.read(productionsProvider), isEmpty);
    expect(backend.calls.where((c) => c.startsWith('DELETE')), isEmpty);
    await app.close();
    await backend.signOut(tester);
  });

  // The Mac app does not ask.
  testWidgets('"Later" on the voice download is remembered', (tester) async {
    final app = await pumpShell(
      tester,
      production: testProduction(),
      script: demoScript(),
      character: 'HAMLET',
      prefs: {'screenshot_mode': false, 'welcome_seen': true},
    );
    app.router.push('/production');
    await app.settle(12);
    expect(find.text('Later'), findsOneWidget);
    await app.tap(find.text('Later'));
    app.router.pop();
    await app.settle();
    app.router.push('/production');
    await app.settle(12);
    expect(find.text('Later'), findsNothing);
    // Still offered, without being in the way.
    expect(find.textContaining('voices aren\'t downloaded'), findsOneWidget);
    await app.close();
  }, skip: Platform.isMacOS);

  testWidgets('an error on the sign-in stream does not break the app', (
    tester,
  ) async {
    final app = await pumpShell(tester);
    backend.failAuthStream();
    await app.settle();
    expect(app.errors, isEmpty);
    expect(tester.takeException(), isNull);
    await app.expectStack('/');
    await app.close();
  });

  testWidgets('a double tap opens a production once', (tester) async {
    final app = await pumpShell(tester);
    await addProductions(app, ['My Play']);
    await tester.runAsync(
      () => app.container
          .read(productionRepositoryProvider)
          .saveScriptLines('My Play', demoScript().lines),
    );
    await tester.tap(find.text('My Play'));
    await tester.tap(find.text('My Play'));
    await app.expectStack('/ > /production');
    await app.settle();
    expect(app.stack, '/ > /production');

    // And again after coming back.
    app.router.pop();
    await app.settle();
    await app.tap(find.text('My Play'));
    await app.expectStack('/ > /production');
    await app.close();
  });

  testWidgets("the organizer's own script is compared each time it is opened", (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await pumpShell(tester);
    await app.container
        .read(productionsProvider.notifier)
        .add(
          testProduction(
            id: 'mine',
            title: 'My Play',
            organizerId: FakeBackend.userId,
          ),
        );
    await tester.runAsync(() async {
      final repository = app.container.read(productionRepositoryProvider);
      await repository.saveScriptLines('mine', demoScript().lines);
    });
    await app.settle();
    var checks = 0;
    backend.tables['productions'] = (request) {
      final asksForVersion =
          request.url.queryParameters['select'] ==
          'script_revision,script_line_count';
      if (asksForVersion && '${request.url}'.contains('eq.mine')) checks++;
      return const <Object?>[];
    };

    await app.tap(find.text('My Play'));
    await app.expectStack('/ > /production');
    await app.settle();
    final first = checks;
    expect(first, greaterThan(0));
    app.router.pop();
    await app.settle();
    expect(checks, first);
    await app.tap(find.text('My Play'));
    await app.expectStack('/ > /production');
    await app.settle();
    expect(checks, first * 2);

    app.router.pop();
    await app.settle();
    await app.tap(find.byTooltip('More for My Play'));
    await app.tap(find.text('Characters'));
    await app.settle();
    expect(checks, first * 3);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a castmate gets changes to scenes and line details, once', (
    tester,
  ) async {
    const id = '33333333-1111-4111-8111-111111111111';
    var lines = [
      for (var i = 0; i < 4; i++) testLine('line$i', 'Line number $i'),
    ];
    var scenes = [testScene('s1', 0, 1), testScene('s2', 2, 3)];
    backend.tables['productions'] = (request) =>
        '${request.url}'.contains('script_revision')
        ? [
            {'script_revision': null, 'script_line_count': lines.length},
          ]
        : const <Object?>[];
    backend.tables['script_lines'] = (_) => [
      for (final (i, line) in lines.indexed) scriptLineToCloudRow(id, line, i),
    ];
    backend.tables['script_scenes'] = (_) =>
        scriptScenesToCloudRows(id, scenes);

    await backend.signIn(tester);
    final app = await pumpShell(tester);
    await app.container
        .read(productionsProvider.notifier)
        .add(testProduction(id: id, title: 'My Play', organizerId: 'director'));
    await app.settle();
    ParsedScript shown() => app.container.read(currentScriptProvider)!;
    final updated = find.textContaining('Script updated from the cast');
    Future<void> openAgain() async {
      app.router.go('/');
      await app.settle();
      await tester.pump(const Duration(seconds: 6)); // the last message goes
      await app.settle(4);
      await app.tap(find.text('My Play'));
      await app.expectStack('/ > /production');
      await app.settle();
    }

    await openAgain();
    expect(shown().scenes, hasLength(2));

    // Two scenes become one; every line stays as it is.
    scenes = [testScene('s1', 0, 3)];
    await openAgain();
    expect(shown().scenes.single.endLineIndex, 3);
    expect(updated, findsOneWidget);

    lines = [
      ...lines.take(3),
      lines.last.copyWith(stageDirection: 'He leaves.'),
    ];
    await openAgain();
    expect(shown().lines.last.stageDirection, 'He leaves.');

    // What was stored on the device is the same as in the cloud now.
    await openAgain();
    expect(updated, findsNothing);

    // Asking for it by hand sees scenes, too.
    Future<void> pull() async {
      await app.tap(find.byTooltip('Open navigation menu'));
      await app.tap(find.text('Pull from Cloud'));
    }

    await pull();
    expect(find.text('You already have the latest script'), findsOneWidget);
    scenes = [testScene('s1', 0, 2), testScene('s2', 3, 3)];
    await pull();
    expect(find.text('Only scenes or line numbers changed'), findsOneWidget);
    await app.tap(find.text('Accept Cloud'));
    expect(shown().scenes, hasLength(2));
    await app.close();
    await backend.signOut(tester);
  });

  group('a production from the cloud', () {
    late List<ScriptLine> lines;
    String? revision;

    Future<ShellApp> start(WidgetTester tester, String id) async {
      backend.tables['productions'] = (request) =>
          '${request.url}'.contains('script_revision')
          ? [
              {
                'script_revision': revision,
                'script_line_count': lines.length,
                'script_scene_count': 0,
              },
            ]
          : const <Object?>[];
      backend.tables['script_lines'] = (_) => [
        for (final (i, line) in lines.indexed)
          scriptLineToCloudRow(id, line, i),
      ];
      backend.tables['script_scenes'] = (_) => const <Object?>[];
      await backend.signIn(tester);
      final app = await pumpShell(tester);
      await app.container
          .read(productionsProvider.notifier)
          .add(
            testProduction(id: id, title: 'My Play', organizerId: 'director'),
          );
      await app.settle();
      return app;
    }

    int shown(ShellApp app) =>
        app.container.read(currentScriptProvider)?.lines.length ?? 0;

    testWidgets('a script cut to a few lines reaches the cast', (tester) async {
      final all = [for (var i = 0; i < 30; i++) testLine('l$i', 'Line $i')];
      lines = all;
      revision = '55555555-1111-4111-8111-111111111111';
      final app = await start(tester, '44444444-1111-4111-8111-111111111111');
      Future<void> openAgain() async {
        app.router.go('/');
        await app.settle();
        await app.tap(find.text('My Play'));
        await app.expectStack('/ > /production');
        await app.settle();
      }

      await openAgain();
      expect(shown(app), 30);
      // Written by an old version, which could stop halfway.
      lines = all.sublist(0, 10);
      revision = null;
      await openAgain();
      expect(shown(app), 30);
      revision = '66666666-1111-4111-8111-111111111111';
      await openAgain();
      expect(shown(app), 10);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('the menu brings the script, and its changes', (tester) async {
      lines = [for (var i = 0; i < 4; i++) testLine('l$i', 'Line $i')];
      revision = '55555555-1111-4111-8111-111111111111';
      final app = await start(tester, '44444444-2222-4111-8111-111111111111');
      Future<void> openFromMenu() async {
        await app.tap(find.byTooltip('More for My Play'));
        await app.tap(find.text('Characters'));
        await app.settle();
      }

      await openFromMenu();
      expect(shown(app), 4);

      // The next start of the app, with a longer script online.
      app.router.go('/');
      await app.settle();
      app.container.read(currentScriptProvider.notifier).state = null;
      app.container.read(currentProductionProvider.notifier).state = null;
      lines = [...lines, testLine('l4', 'Line 4')];
      revision = '66666666-1111-4111-8111-111111111111';
      await openFromMenu();
      expect(shown(app), 5);
      await app.close();
      await backend.signOut(tester);
    });
  });

  testWidgets('the web editor link can be shared on an iPad', (tester) async {
    await FakeBackend.instance.signIn(tester);
    for (final size in [phone, tablet]) {
      final app = await pumpShell(tester, size: size);
      final productions = app.container.read(productionsProvider.notifier);
      await productions.add(
        testProduction(
          id: 'shared',
          title: 'Shared',
          organizerId: FakeBackend.userId,
        ),
      );
      await productions.add(testProduction(id: 'here', title: 'Only Here'));
      await app.settle();
      FakeBackend.instance.rpc['create_production'] = (_) =>
          FakeBackend.jsonResponse({'message': 'offline'}, 503);
      await tester.runAsync(
        () => productions.addPendingCloudCreation(
          testProduction(
            id: 'waiting',
            title: 'Waiting',
            organizerId: FakeBackend.userId,
          ),
        ),
      );
      await app.settle();
      for (final title in ['Only Here', 'Waiting']) {
        await app.tap(find.byTooltip('More for $title'));
        expect(find.text('Edit on Web'), findsNothing);
        await tester.tapAt(const Offset(2, 2));
        await app.settle();
      }
      await app.tap(find.byTooltip('More for Shared'));
      await app.tap(find.text('Edit on Web'));
      expect(app.errors, isEmpty);
      expect(sharedTexts, hasLength(1));
      expect(sharedWithOrigin, isTrue);
      await app.close();
    }
    await FakeBackend.instance.signOut(tester);
  });
}
