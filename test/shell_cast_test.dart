import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/services/demo_production_service.dart';
import 'package:castcircle/features/cast_manager/cast_manager_screen.dart';
import 'package:castcircle/features/cast_manager/invite_text.dart';
import 'package:castcircle/features/cast_manager/share_production.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/shell_harness.dart';

const _productionId = '22222222-2222-4222-8222-222222222222';

CastMemberModel _member(
  String id,
  String character, {
  String name = 'Alex',
  bool joined = false,
}) => CastMemberModel(
  id: id,
  productionId: _productionId,
  userId: joined ? 'user-$name' : null,
  characterName: character,
  displayName: name,
  role: CastRole.primary,
  invitedAt: DateTime(2026),
  joinedAt: joined ? DateTime(2026) : null,
);

void main() {
  final backend = FakeBackend.instance;
  late List<Map<String, Object?>> roster;
  setUpAll(backend.start);
  setUp(() {
    backend.reset();
    roster = [];
    backend.rpc['fetch_cast_for_join'] = (_) => roster;
  });

  Map<String, Object?> cloudRow(CastMemberModel member) => {
    'id': member.id,
    'character_name': member.characterName,
    'role': 'actor',
    'is_claimed': member.hasJoined,
    'user_id': member.userId,
    'display_name': member.displayName,
    'contact_info': member.contactInfo,
    'invited_at': '2026-01-01T00:00:00Z',
    'joined_at': member.hasJoined ? '2026-01-01T00:00:00Z' : null,
  };

  Future<ShellApp> open(
    WidgetTester tester, {
    String organizerId = FakeBackend.userId,
    List<CastMemberModel> cast = const [],
    String id = _productionId,
  }) async {
    roster = [for (final member in cast) cloudRow(member)];
    final app = await pumpShell(
      tester,
      production: testProduction(
        id: id,
        organizerId: organizerId,
        joinCode: 'ABC234',
      ),
      script: demoScript(),
      character: 'HAMLET',
    );
    app.router.push('/cast');
    await app.settle();
    for (final member in cast) {
      await app.container.read(castMembersProvider.notifier).save(member);
    }
    await app.settle();
    return app;
  }

  List<CastMemberModel> members(ShellApp app) =>
      app.container.read(castMembersProvider);

  group('removing someone', () {
    testWidgets('who has joined asks first', (tester) async {
      await backend.signIn(tester);
      final app = await open(
        tester,
        cast: [_member('m1', 'BARNARDO', joined: true)],
      );
      await app.tap(find.byTooltip('Remove Alex from role').first);
      expect(find.text('Remove Alex from Hamlet?'), findsOneWidget);
      expect(find.textContaining('lose access'), findsOneWidget);
      expect(members(app), hasLength(1));
      backend.tables['cast_members'] = (request) => request.method == 'DELETE'
          ? [
              {'id': 'm1'},
            ]
          : [];

      await app.tap(find.text('Cancel'));
      expect(members(app), hasLength(1));

      await app.tap(find.byTooltip('Remove Alex from role').first);
      await app.tap(find.widgetWithText(FilledButton, 'Remove'));
      expect(members(app), isEmpty);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('who keeps another part is not told they lose access', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(
        tester,
        cast: [
          _member('m1', 'BARNARDO', joined: true),
          _member('m2', 'HAMLET', joined: true),
        ],
      );
      expect(find.text('Also plays HAMLET'), findsOneWidget);
      await app.tap(find.byTooltip('Remove Alex from role').first);
      expect(find.textContaining('lose access'), findsNothing);
      expect(
        find.textContaining('They keep their other parts'),
        findsOneWidget,
      );
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('a pending invite goes at once and can be undone', (
      tester,
    ) async {
      final app = await open(tester, organizerId: 'local', id: 'p1');
      final pending = CastMemberModel(
        id: 'm1',
        productionId: 'p1',
        characterName: 'BARNARDO',
        displayName: 'Alex',
        role: CastRole.primary,
        invitedAt: DateTime(2026),
      );
      await app.container.read(castMembersProvider.notifier).save(pending);
      await app.settle();
      await app.tap(find.byTooltip('Remove Alex from role').first);
      expect(find.byType(AlertDialog), findsNothing);
      expect(members(app), isEmpty);

      await tester.tap(find.text('Undo'));
      await app.settle();
      expect(members(app).single.displayName, 'Alex');
      await app.close();
    });
  });

  testWidgets('someone in the cast can be given a second part', (tester) async {
    await backend.signIn(tester);
    final app = await open(
      tester,
      cast: [_member('m1', 'BARNARDO', joined: true)],
    );
    await app.tap(find.text('Assign Primary').first);
    await app.tap(find.widgetWithText(ActionChip, 'Alex'));
    await app.tap(find.widgetWithText(FilledButton, 'Assign'));
    await app.settle();
    final alex = members(app).where((m) => m.displayName == 'Alex');
    expect(alex, hasLength(2));
    expect(alex.map((m) => m.characterName).toSet(), hasLength(2));
    expect(find.textContaining('Also plays'), findsWidgets);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('an invitation that cannot be sent is kept for later', (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await open(tester);
    backend.tables['cast_members'] = (_) =>
        throw http.ClientException('no route');
    await app.tap(find.text('Assign Primary').first);
    await tester.enterText(
      find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          )
          .first,
      'Robin',
    );
    await app.tap(find.widgetWithText(FilledButton, 'Assign'));
    await app.settle();
    expect(members(app).single.displayName, 'Robin');
    expect(app.container.read(pendingCastInvitationProvider), hasLength(1));
    expect(find.textContaining('when you\'re back online'), findsOneWidget);
    expect(find.textContaining('no route'), findsNothing);
    // An invite nobody could use must not be shared.
    expect(sharedTexts, isEmpty);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('the organizer can take a part', (tester) async {
    await backend.signIn(tester);
    final app = await open(tester);
    backend.rpc['join_production'] = (args) {
      final row = {
        'id': '66666666-6666-4666-8666-666666666666',
        'character_name': args['char_name'],
        'role': 'actor',
        'is_claimed': true,
        'user_id': FakeBackend.userId,
        'display_name': 'Me',
        'joined_at': '2026-12-22T00:00:00Z',
      };
      roster.add(row);
      return {'id': row['id']};
    };
    await app.tap(find.text('Assign Primary').first);
    await app.tap(find.text('I\'m playing this'));
    await app.settle();
    expect(members(app).single.userId, FakeBackend.userId);
    expect(find.textContaining('You\'re playing'), findsOneWidget);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('an actor sees the cast but cannot change it', (tester) async {
    await backend.signIn(tester);
    final app = await open(
      tester,
      organizerId: 'someone-else',
      cast: [_member('m1', 'BARNARDO')],
    );
    expect(find.text('Alex'), findsOneWidget);
    expect(find.byTooltip('Remove Alex from role'), findsNothing);
    expect(find.textContaining('Assign'), findsNothing);
    expect(find.textContaining('Invite actor'), findsNothing);
    await app.close();
    await backend.signOut(tester);
  });

  group('inviting', () {
    test('the message works for someone without the app', () {
      final text = inviteText(
        productionTitle: 'Hamlet',
        joinCode: 'ABC234',
        characterName: 'OPHELIA',
        actorName: 'Sam',
      );
      expect(text, contains('play OPHELIA in "Hamlet"'));
      expect(text, contains(getTheAppUrl));
      expect(text, contains('enter ABC234'));
      expect(text, contains('castcircle://'));
      expect(
        text.indexOf(getTheAppUrl),
        lessThan(text.indexOf('castcircle://')),
      );
    });

    testWidgets('sharing the code sends that message', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester);
      await app.tap(find.byTooltip('Share code'));
      expect(sharedTexts.single, contains(getTheAppUrl));
      expect(sharedTexts.single, contains('ABC234'));
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets(
      'an email address can be typed, and refused contacts explained',
      (tester) async {
        await backend.signIn(tester);
        final app = await open(tester);
        await app.tap(find.text('Assign Primary').first);
        final fields = tester.widgetList<TextField>(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
        );
        expect(fields.last.keyboardType, TextInputType.emailAddress);

        contactPickerError = PlatformException(code: 'denied');
        await app.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byIcon(Icons.contacts),
          ),
        );
        expect(find.textContaining('Allow Contacts for CastCircle'), findsOne);
        await app.close();
        await backend.signOut(tester);
      },
    );

    testWidgets('bulk setup has the same keyboard and message', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester);
      app.router.push('/cast-setup');
      await app.settle();
      final fields = tester.widgetList<TextField>(find.byType(TextField));
      expect(
        fields.where((f) => f.keyboardType == TextInputType.phone),
        isEmpty,
      );
      expect(
        fields.where((f) => f.keyboardType == TextInputType.emailAddress),
        isNotEmpty,
      );
      contactPickerError = PlatformException(code: 'denied');
      await app.tap(find.byTooltip('Pick from contacts').first);
      expect(find.textContaining('Allow Contacts for CastCircle'), findsOne);
      await app.close();
      await backend.signOut(tester);
    });
  });

  group('a production on this device only', () {
    testWidgets('offers sharing instead of a code that opens nothing', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(tester, organizerId: 'local', id: 'p1');
      expect(find.text('ABC234'), findsNothing);
      expect(find.text('Share with a cast'), findsOneWidget);
      await app.tap(find.text('Share with a cast'));
      expect(find.textContaining('Sharing uploads the script'), findsOneWidget);
      await app.tap(find.text('Not now'));
      expect(find.byType(AlertDialog), findsNothing);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('bulk setup saves the cast without dead invite links', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(tester, organizerId: 'local', id: 'p1');
      app.router.push('/cast-setup');
      await app.settle();
      await tester.enterText(find.byType(TextField).first, 'Robin');
      await app.settle();
      await app.tap(find.widgetWithText(TextButton, 'Save'));
      expect(members(app).single.displayName, 'Robin');
      expect(app.container.read(pendingCastInvitationProvider), isEmpty);
      expect(find.textContaining('castcircle://'), findsNothing);
      expect(find.textContaining('share this production'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('offers it on the hub too', (tester) async {
      await backend.signIn(tester);
      final app = await pumpShell(
        tester,
        production: testProduction(),
        script: demoScript(),
        character: 'HAMLET',
      );
      app.router.push('/production');
      await app.settle();
      await app.tap(find.byTooltip('Share with a cast'));
      expect(find.textContaining('Sharing uploads the script'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('asks a guest to sign in', (tester) async {
      final app = await open(tester, organizerId: 'local', id: 'p1');
      expect(find.text('Share with a cast'), findsNothing);
      await app.tap(find.text('Sign in to share'));
      await app.expectStack('/auth');
      await app.close();
    });

    testWidgets('the demo is never shareable', (tester) async {
      expect(
        canShareWithCast(
          testProduction(id: DemoProductionService.productionId),
        ),
        isFalse,
      );
      expect(canShareWithCast(testProduction()), isTrue);
      expect(
        canShareWithCast(testProduction(organizerId: FakeBackend.userId)),
        isFalse,
      );
    });

    testWidgets('is only uploaded after agreeing, and stays open', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(tester, organizerId: 'local', id: 'p1');
      final uploaded = <String>[];
      Future<Production> share(WidgetRef ref, Production production) async {
        uploaded.add(production.id);
        // The real one updates the open production too.
        return ref
            .read(currentProductionProvider.notifier)
            .state = testProduction(
          id: production.id,
          organizerId: FakeBackend.userId,
          joinCode: 'NEW234',
        );
      }

      final screen = tester.element(find.byType(CastManagerScreen));
      final script = app.container.read(currentScriptProvider);
      for (final answer in ['Not now', 'Upload and share']) {
        final done = offerToShareWithCast(
          screen,
          screen as WidgetRef,
          testProduction(),
          share: share,
        );
        await app.settle();
        expect(uploaded, isEmpty);
        await app.tap(find.text(answer));
        await tester.runAsync(() => done);
        await app.settle();
      }
      expect(uploaded, ['p1']);
      expect(app.container.read(currentScriptProvider), same(script));
      expect(find.text('NEW234'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('a failed upload says the production is safe', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester, organizerId: 'local', id: 'p1');
      final screen = tester.element(find.byType(CastManagerScreen));
      final done = offerToShareWithCast(
        screen,
        screen as WidgetRef,
        testProduction(),
        share: (_, __) async => throw http.ClientException('no route'),
      );
      await app.settle();
      await app.tap(find.text('Upload and share'));
      expect(await done, isFalse);
      expect(find.textContaining('still safe on this device'), findsOneWidget);
      expect(find.textContaining('no route'), findsNothing);
      await app.close();
      await backend.signOut(tester);
    });
  });
}
