import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/features/rehearsal/rehearsal_labels.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

CastMemberModel _myPart(String id, String character) => CastMemberModel(
  id: id,
  productionId: 'p1',
  userId: FakeBackend.userId,
  characterName: character,
  displayName: 'Sam',
  role: CastRole.primary,
  invitedAt: DateTime(2026),
  joinedAt: DateTime(2026),
);

Future<ShellApp> _openHub(
  WidgetTester tester, {
  Size size = phone,
  String? character = 'HAMLET',
  bool script = true,
  String organizerId = 'local',
}) async {
  final app = await pumpShell(
    tester,
    size: size,
    production: testProduction(organizerId: organizerId, joinCode: 'ABC234'),
    script: script ? demoScript() : null,
    character: character,
  );
  app.router.push('/production');
  await app.settle();
  return app;
}

void main() {
  setUpAll(FakeBackend.instance.start);
  setUp(FakeBackend.instance.reset);

  group('hub menu', () {
    for (final (name, size) in [('tablet', tablet), ('phone', phone)]) {
      testWidgets('$name: Back from a menu page returns to the hub', (
        tester,
      ) async {
        final app = await _openHub(tester, size: size);
        if (size == phone) await app.tap(find.byIcon(Icons.menu));
        await app.tap(find.text('Edit Script'));
        await app.expectStack('/ > /production > /editor');

        app.router.pop();
        await app.settle();
        await app.expectStack('/ > /production');
        expect(app.errors, isEmpty);
        await app.close();
      });
    }

    testWidgets('tablet: works when the hub is the only page', (tester) async {
      final app = await pumpShell(
        tester,
        size: tablet,
        production: testProduction(),
        script: demoScript(),
      );
      app.router.go('/production');
      await app.settle();
      await app.tap(find.text('Manage Cast'));
      await app.expectStack('/production > /cast');
      expect(app.errors, isEmpty);
      await app.close();
    });
  });

  testWidgets('Back leaves the join screen when it is the only page', (
    tester,
  ) async {
    for (final system in [false, true]) {
      final app = await pumpShell(tester);
      app.router.go('/join');
      await app.settle();
      await app.expectStack('/join');
      if (system) {
        await tester.binding.handlePopRoute();
        await app.settle();
      } else {
        await app.tap(find.byTooltip('Back'));
      }
      await app.expectStack('/');
      expect(app.errors, isEmpty);
      await app.close();
    }
  });

  group('starting a scene with no character chosen', () {
    testWidgets('asks who you are playing first', (tester) async {
      final app = await _openHub(tester, character: null);
      await app.tap(find.text('ACT III, Scene 1'));
      await app.expectStack('/ > /production');
      expect(find.text('Who are you playing?'), findsOneWidget);

      await app.tap(find.widgetWithText(ListTile, 'HAMLET'));
      expect(app.container.read(rehearsalCharacterProvider), 'HAMLET');
      await app.expectStack('/ > /production > /rehearsal');
      await app.close();
    });

    testWidgets('"Just listen" switches to Listen', (tester) async {
      final app = await _openHub(tester, character: null);
      await app.tap(find.text('ACT III, Scene 1'));
      await app.tap(find.text('Just listen'));
      expect(
        app.container.read(rehearsalModeProvider),
        RehearsalMode.readthrough,
      );
      expect(app.container.read(rehearsalCharacterProvider), isNull);
      await app.expectStack('/ > /production > /rehearsal');
      await app.close();
    });

    testWidgets('dismissing the question stays on the hub', (tester) async {
      final app = await _openHub(tester, character: null);
      await app.tap(find.text('ACT III, Scene 1'));
      await tester.tapAt(const Offset(10, 40));
      await app.settle();
      expect(find.text('Who are you playing?'), findsNothing);
      await app.expectStack('/ > /production');
      await app.close();
    });

    testWidgets('Listen starts straight away', (tester) async {
      final app = await _openHub(tester, character: null);
      app.container.read(rehearsalModeProvider.notifier).state =
          RehearsalMode.readthrough;
      await app.settle();
      await app.tap(find.text('ACT III, Scene 1'));
      await app.expectStack('/ > /production > /rehearsal');
      await app.close();
    });
  });

  testWidgets('each mode is named and described', (tester) async {
    final app = await _openHub(tester);
    final described = <String>{};
    for (final mode in RehearsalMode.values) {
      await app.tap(find.text(rehearsalModeLabel(mode)));
      expect(app.container.read(rehearsalModeProvider), mode);
      described.addAll(
        [
          'Hear the whole scene, your lines included.',
          'Hear everyone else, and say your lines when they come up.',
          'Only your lines and the one before each.',
        ].where((text) => find.text(text).evaluate().isNotEmpty),
      );
    }
    expect(described, hasLength(RehearsalMode.values.length));
    expect(find.textContaining('blind'), findsNothing);
    await app.close();
  });

  testWidgets('an actor with two parts sees both and picks one', (
    tester,
  ) async {
    await FakeBackend.instance.signIn(tester);
    final app = await _openHub(
      tester,
      character: null,
      organizerId: 'someone-else',
    );
    final cast = app.container.read(castMembersProvider.notifier);
    await cast.save(_myPart('m1', 'HAMLET'));
    await cast.save(_myPart('m2', 'BARNARDO'));
    await app.settle();

    expect(find.text('Your parts:'), findsOneWidget);
    expect(app.container.read(rehearsalCharacterProvider), isNotNull);
    await app.tap(find.widgetWithText(ChoiceChip, 'BARNARDO'));
    expect(app.container.read(rehearsalCharacterProvider), 'BARNARDO');
    await app.tap(find.widgetWithText(ChoiceChip, 'HAMLET'));
    expect(app.container.read(rehearsalCharacterProvider), 'HAMLET');
    expect(app.preferences.getString('rehearsal_character_p1'), 'HAMLET');
    await app.close();
    await FakeBackend.instance.signOut(tester);
  });

  group('a joined production without its script', () {
    testWidgets('says nobody has added one, and shows it once it arrives', (
      tester,
    ) async {
      await FakeBackend.instance.signIn(tester);
      final app = await _openHub(
        tester,
        script: false,
        organizerId: 'someone-else',
      );
      await app.tap(find.text('Try again'));
      expect(find.textContaining('hasn\'t added the script'), findsOneWidget);
      expect(find.text('Import Script'), findsNothing);

      FakeBackend.instance.tables['script_lines'] = (_) => [
        {
          'id': '11111111-1111-4111-8111-111111111111',
          'production_id': 'p1',
          'act': 'ACT I',
          'scene': 'Scene 1',
          'line_number': 1,
          'order_index': 0,
          'character': 'HAMLET',
          'line_text': 'To be, or not to be.',
          'line_type': 'dialogue',
          'stage_direction': '',
        },
      ];
      await app.tap(find.text('Check again'));
      expect(app.container.read(currentScriptProvider)?.lines, hasLength(1));
      expect(find.textContaining('hasn\'t added the script'), findsNothing);
      await app.close();
      await FakeBackend.instance.signOut(tester);
    });

    testWidgets('does not blame the director when it could not be loaded', (
      tester,
    ) async {
      await FakeBackend.instance.signIn(tester);
      FakeBackend.instance.tables['script_lines'] = (_) =>
          FakeBackend.jsonResponse({'message': 'boom'}, 500);
      final app = await _openHub(
        tester,
        script: false,
        organizerId: 'someone-else',
      );
      await app.tap(find.text('Try again'));
      expect(find.text('Couldn\'t load the script'), findsOneWidget);
      expect(find.textContaining('hasn\'t added'), findsNothing);
      expect(find.textContaining('boom'), findsNothing);
      await app.close();
      await FakeBackend.instance.signOut(tester);
    });
  });
}
