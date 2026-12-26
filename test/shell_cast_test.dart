import 'dart:async';

import 'package:castcircle/data/models/cast_member_model.dart';
import 'package:castcircle/data/models/production_models.dart';
import 'package:castcircle/data/services/demo_production_service.dart';
import 'package:castcircle/features/cast_manager/cast_manager_screen.dart';
import 'package:castcircle/core/constants.dart';
import 'package:castcircle/core/invite_text.dart';
import 'package:castcircle/features/cast_manager/share_production.dart';
import 'package:castcircle/main.dart' show databaseProvider;
import 'package:castcircle/data/services/voice_config_service.dart';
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

    // As in the app, where every open production is stored.
    Future<void> store(ShellApp app) async {
      await app.container
          .read(productionsProvider.notifier)
          .add(app.container.read(currentProductionProvider)!);
      await app.settle();
    }

    String? shownCode(ShellApp app) =>
        app.container.read(currentProductionProvider)?.joinCode;

    // The code in force on the pretend server.
    var serverCode = 'ABC234';
    void answerRemoval({bool replyLost = false}) {
      serverCode = 'ABC234';
      backend.tables['productions'] = (_) => [
        {'id': _productionId, 'join_code': serverCode},
      ];
      backend.rpc['remove_cast_member'] = (body) {
        roster.removeWhere((row) => row['id'] == body['p_member_id']);
        serverCode = 'NEW567';
        if (replyLost) throw http.ClientException('connection closed');
        return {'removed': true, 'join_code': serverCode};
      };
    }

    for (final replyLost in [false, true]) {
      testWidgets('changes the join code (reply lost: $replyLost)', (
        tester,
      ) async {
        await backend.signIn(tester);
        answerRemoval(replyLost: replyLost);
        final app = await open(
          tester,
          cast: [_member('m1', 'BARNARDO', joined: true)],
        );
        await store(app);
        expect(find.text('ABC234'), findsOneWidget);
        await app.tap(find.byTooltip('Remove Alex from role').first);
        await app.tap(find.widgetWithText(FilledButton, 'Remove'));
        await app.settle();
        expect(members(app), isEmpty);
        expect(backend.bodies['rpc/remove_cast_member'], [
          {'p_production_id': _productionId, 'p_member_id': 'm1'},
        ]);
        expect(shownCode(app), 'NEW567');
        expect(find.textContaining('is now NEW567'), findsOneWidget);
        final stored = await tester.runAsync(
          () => app.container
              .read(productionRepositoryProvider)
              .getProduction(_productionId),
        );
        expect(stored!.joinCode, 'NEW567');
        await app.close();
        await backend.signOut(tester);
      });
    }

    testWidgets('can leave the join code as it is', (tester) async {
      await backend.signIn(tester);
      answerRemoval();
      final app = await open(
        tester,
        cast: [_member('m1', 'BARNARDO', joined: true)],
      );
      backend.tables['cast_members'] = (request) => request.method == 'DELETE'
          ? [
              {'id': 'm1'},
            ]
          : [];
      await app.tap(find.byTooltip('Remove Alex from role').first);
      await app.tap(find.text('Change the join code'));
      await app.tap(find.widgetWithText(FilledButton, 'Remove'));
      expect(members(app), isEmpty);
      expect(backend.calls, isNot(contains('rpc/remove_cast_member')));
      expect(shownCode(app), 'ABC234');
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('says so when an older server keeps the join code', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(
        tester,
        cast: [_member('m1', 'BARNARDO', joined: true)],
      );
      backend.tables['cast_members'] = (request) => request.method == 'DELETE'
          ? [
              {'id': 'm1'},
            ]
          : [];
      await app.tap(find.byTooltip('Remove Alex from role').first);
      await app.tap(find.widgetWithText(FilledButton, 'Remove'));
      expect(members(app), isEmpty);
      expect(find.textContaining('code is still the same'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('the join code can be changed on its own', (tester) async {
      await backend.signIn(tester);
      answerRemoval();
      backend.rpc['change_join_code'] = (_) => serverCode = 'NEW567';
      final app = await open(tester);
      await store(app);
      await app.tap(find.byTooltip('Change code'));
      await app.tap(find.text('Cancel'));
      expect(backend.calls, isNot(contains('rpc/change_join_code')));
      await app.tap(find.byTooltip('Change code'));
      await app.tap(find.widgetWithText(FilledButton, 'Change'));
      expect(find.text('NEW567'), findsOneWidget);
      // Changed again on another device.
      serverCode = 'WEB789';
      app.router.pop();
      await app.settle();
      app.router.push('/cast');
      await app.settle();
      expect(find.text('WEB789'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('a code changed on another device arrives at home', (
      tester,
    ) async {
      await backend.signIn(tester);
      answerRemoval();
      final app = await open(tester);
      await store(app);
      serverCode = 'WEB789';
      backend.tables['cast_members'] = (_) => [
        {'production_id': _productionId},
      ];
      app.router.go('/production');
      await app.settle();
      app.router.go('/');
      await app.settle();
      expect(shownCode(app), 'WEB789');
      expect(app.container.read(productionsProvider).single.joinCode, 'WEB789');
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

    for (final joinedMeanwhile in [false, true]) {
      testWidgets('an invitation says what the join code still does '
          '(joined meanwhile: $joinedMeanwhile)', (tester) async {
        await backend.signIn(tester);
        answerRemoval();
        backend.rpc['remove_cast_member'] = (body) {
          roster.removeWhere((row) => row['id'] == body['p_member_id']);
          if (joinedMeanwhile) serverCode = 'NEW567';
          return {'removed': true, 'join_code': serverCode};
        };
        final app = await open(tester, cast: [_member('m1', 'BARNARDO')]);
        await store(app);
        await app.tap(find.byTooltip('Remove Alex from role').first);
        await app.settle();
        expect(members(app), isEmpty);
        expect(shownCode(app), serverCode);
        expect(
          find.textContaining(
            joinedMeanwhile ? 'is now NEW567' : 'can still join',
          ),
          findsOneWidget,
        );
        expect(find.text('Undo'), findsOneWidget);
        await app.close();
        await backend.signOut(tester);
      });
    }

    Future<ShellApp> withdraw(WidgetTester tester) async {
      final app = await open(tester, organizerId: 'local', id: 'p1');
      await app.container
          .read(castMembersProvider.notifier)
          .save(
            CastMemberModel(
              id: 'm1',
              productionId: 'p1',
              characterName: 'BARNARDO',
              displayName: 'Alex',
              role: CastRole.primary,
              invitedAt: DateTime(2026),
            ),
          );
      await app.settle();
      await app.tap(find.byTooltip('Remove Alex from role').first);
      app.router.pop();
      await app.settle();
      expect(find.byType(CastManagerScreen), findsNothing);
      return app;
    }

    testWidgets('and undone after leaving the screen', (tester) async {
      final app = await withdraw(tester);
      await tester.tap(find.text('Undo'));
      await app.settle();
      expect(app.errors, isEmpty);
      expect(members(app).single.displayName, 'Alex');
      await app.close();
    });

    testWidgets('and says so when undoing fails', (tester) async {
      final app = await withdraw(tester);
      await app.container
          .read(databaseProvider)
          .customStatement('DROP TABLE cast_members');
      await tester.tap(find.text('Undo'));
      await app.settle();
      expect(app.errors, isEmpty);
      expect(find.textContaining('Couldn\'t bring back Alex'), findsOneWidget);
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

  /// Creating and claiming invitations. [oneRowEach] acts like the server from
  /// before one person could hold several parts.
  void serveInvitations({bool oneRowEach = false}) {
    backend.rpc['create_cast_invitation'] = (args) {
      final row = <String, Object?>{
        'id': args['p_id'],
        'production_id': args['p_production_id'],
        'character_name': args['p_character_name'],
        'display_name': args['p_display_name'],
        'contact_info': args['p_contact_info'],
        'role': args['p_role'],
        'user_id': null,
        'is_claimed': false,
        'invited_at': '2026-12-22T00:00:00Z',
        'joined_at': null,
      };
      roster.add(row);
      return row;
    };
    backend.rpc['claim_cast_invitation'] = (args) {
      if (oneRowEach) {
        return FakeBackend.jsonResponse({
          'code': '23505',
          'message': 'duplicate key value violates unique constraint',
        }, 409);
      }
      roster.singleWhere((row) => row['id'] == args['member_id'])
        ..['user_id'] = FakeBackend.userId
        ..['is_claimed'] = true
        ..['joined_at'] = '2026-12-22T00:00:00Z';
      return 'claimed';
    };
    backend.tables['cast_members'] = (request) {
      if (request.method != 'DELETE') return [];
      final id = request.url.queryParameters['id']!.substring('eq.'.length);
      final gone = [
        for (final row in roster)
          if (row['id'] == id) {'id': id},
      ];
      roster.removeWhere((row) => row['id'] == id);
      return gone;
    };
  }

  /// The organizer's own row, as the server makes it: without a name.
  Map<String, Object?> organizerRow() => {
    'id': '77777777-7777-4777-8777-777777777777',
    'character_name': '',
    'display_name': '',
    'role': 'organizer',
    'is_claimed': true,
    'user_id': FakeBackend.userId,
    'joined_at': '2026-01-01T00:00:00Z',
  };

  Future<void> giveName(ShellApp app, String name) async {
    expect(find.text('What\'s your name?'), findsOneWidget);
    await app.tester.enterText(
      find.widgetWithText(TextField, 'Your name'),
      name,
    );
    await app.settle(2);
    await app.tap(find.widgetWithText(FilledButton, 'Take Part'));
    await app.settle();
  }

  for (final (button, role) in [
    ('Assign Primary', CastRole.primary),
    ('Assign Understudy', CastRole.understudy),
  ]) {
    testWidgets('the organizer can take a part: $button', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester);
      roster.add(organizerRow());
      serveInvitations();
      await app.tap(find.text(button).first);
      await app.tap(find.text('I\'m playing this'));
      await giveName(app, 'Sam');
      final mine = members(app).singleWhere((m) => m.characterName.isNotEmpty);
      expect(mine.userId, FakeBackend.userId);
      expect(mine.role, role);
      expect(mine.displayName, 'Sam');
      expect(
        find.textContaining(
          role == CastRole.primary ? 'You\'re playing' : 'You\'re understudy',
        ),
        findsOneWidget,
      );

      // The name is known now, so it is not asked for again.
      await app.tap(find.text('Assign Primary').at(1));
      await app.tap(find.text('I\'m playing this'));
      expect(find.text('What\'s your name?'), findsNothing);
      expect(roster.where((row) => row['display_name'] == 'Sam'), hasLength(2));
      await app.close();
      await backend.signOut(tester);
    });
  }

  testWidgets('taking a part can be called off at the name', (tester) async {
    await backend.signIn(tester);
    final app = await open(tester);
    roster.add(organizerRow());
    serveInvitations();
    await app.tap(find.text('Assign Primary').first);
    await app.tap(find.text('I\'m playing this'));
    await app.tap(find.text('Cancel'));
    expect(roster, hasLength(1));
    expect(backend.calls, isNot(contains('rpc/create_cast_invitation')));
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('an older server that allows one part leaves nothing behind', (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await open(tester);
    roster.add(organizerRow());
    serveInvitations(oneRowEach: true);
    await app.tap(find.text('Assign Understudy').first);
    await app.tap(find.text('I\'m playing this'));
    await giveName(app, 'Sam');
    expect(roster, hasLength(1));
    expect(members(app).where((m) => m.characterName.isNotEmpty), isEmpty);
    expect(find.textContaining('couldn\'t be saved'), findsOneWidget);
    await app.close();
    await backend.signOut(tester);
  });

  group('people who are gone from the server', () {
    /// Open the cast with [local] already on the device.
    Future<ShellApp> reopen(
      WidgetTester tester, {
      required List<CastMemberModel> local,
      CastMemberModel? queued,
    }) async {
      final app = await pumpShell(
        tester,
        production: testProduction(
          id: _productionId,
          organizerId: FakeBackend.userId,
          joinCode: 'ABC234',
        ),
        script: demoScript(),
        character: 'HAMLET',
      );
      final cast = app.container.read(castMembersProvider.notifier);
      for (final member in local) {
        await cast.save(member);
      }
      if (queued != null) await cast.savePendingInvitations([queued]);
      app.router.push('/cast');
      await app.settle(16);
      return app;
    }

    testWidgets('leave the list, invitations never sent stay', (tester) async {
      await backend.signIn(tester);
      final stays = _member('m1', 'BARNARDO', joined: true);
      roster = [cloudRow(stays)];
      backend.rpc['create_cast_invitation'] = (_) =>
          throw http.ClientException('no route');
      final app = await reopen(
        tester,
        local: [
          stays,
          _member('m2', 'HORATIO', name: 'Gone', joined: true),
          // Left behind by build 168, which did not queue invitations.
          _member('m3', 'MARCELLUS', name: 'Never sent'),
          _member('m5', 'BARNARDO', name: 'Replaced'),
        ],
        queued: _member('m4', 'FRANCISCO', name: 'Queued'),
      );
      expect(
        members(app).map((m) => m.id),
        unorderedEquals(['m1', 'm3', 'm4']),
      );
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('are kept while the roster cannot be read', (tester) async {
      await backend.signIn(tester);
      backend.rpc['fetch_cast_for_join'] = (_) =>
          throw http.ClientException('no route');
      final app = await reopen(
        tester,
        local: [_member('m2', 'HORATIO', joined: true)],
      );
      expect(members(app), hasLength(1));
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('can be removed', (tester) async {
      await backend.signIn(tester);
      final alex = _member('m1', 'BARNARDO', joined: true);
      final app = await open(tester, cast: [alex]);
      // Nothing is deleted, and the roster still has the row: a real refusal.
      await app.tap(find.byTooltip('Remove Alex from role').first);
      await app.tap(find.widgetWithText(FilledButton, 'Remove'));
      expect(members(app), hasLength(1));
      expect(find.textContaining('Couldn\'t remove Alex'), findsOneWidget);

      // Alex has left meanwhile.
      roster = [];
      await app.tap(find.byTooltip('Remove Alex from role').first);
      await app.tap(find.widgetWithText(FilledButton, 'Remove'));
      expect(members(app), isEmpty);
      await app.close();
      await backend.signOut(tester);
    });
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
      final text = InviteText.forCharacter(
        productionTitle: 'Hamlet',
        joinCode: 'ABC234',
        characterName: 'OPHELIA',
        actorName: 'Sam',
      );
      expect(text, contains('play OPHELIA in "Hamlet"'));
      expect(text, contains(AppConstants.iosBetaUrl));
      expect(text, contains('enter join code ABC234'));
      expect(text, contains('castcircle://'));
      expect(
        text.indexOf(AppConstants.iosBetaUrl),
        lessThan(text.indexOf('castcircle://')),
      );
    });

    testWidgets('an understudy is invited as one', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester);
      serveInvitations();
      await app.tap(find.text('Assign Understudy').first);
      await tester.enterText(
        find.widgetWithText(TextField, 'Actor name'),
        'Kim',
      );
      await app.tap(find.widgetWithText(FilledButton, 'Assign'));
      await app.settle();
      expect(sharedTexts.single, contains('invited to understudy'));
      expect(sharedTexts.single, contains('role=understudy'));

      await app.tap(find.byTooltip('Send Kim a reminder').first);
      expect(sharedTexts.last, contains('role=understudy'));
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('sharing the code sends that message', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester);
      await app.tap(find.byTooltip('Share code'));
      expect(sharedTexts.single, contains(AppConstants.iosBetaUrl));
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

  group('renaming a character', () {
    Future<ShellApp> rename(WidgetTester tester, String id) async {
      await backend.signIn(tester);
      final app = await pumpShell(
        tester,
        production: testProduction(id: id, organizerId: FakeBackend.userId),
        script: demoScript(),
      );
      app.router.push('/characters');
      await app.settle();
      await app.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, 'BARNARDO'),
          matching: find.byTooltip('Character options'),
        ),
      );
      await app.tap(find.text('Rename'));
      await tester.enterText(find.byType(TextField), 'GUARD');
      await app.tap(find.widgetWithText(FilledButton, 'Rename'));
      await app.settle();
      return app;
    }

    testWidgets('moves an actor this device has not seen yet', (tester) async {
      roster = [
        cloudRow(_member('m8', 'BARNARDO', joined: true)),
        cloudRow(_member('m9', 'FRANCISCO', joined: true)),
      ];
      final renamed = <String>[];
      backend.tables['cast_members'] = (request) {
        if (request.method == 'PATCH') renamed.add(request.url.query);
        return [
          {'id': 'm8'},
        ];
      };
      final app = await rename(tester, 'p-rename');
      expect(renamed.single, contains('id=eq.m8'));
      expect(members(app).single.characterName, 'GUARD');
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('also when the screen is closed at once', (tester) async {
      final read = Completer<void>();
      backend.rpc['fetch_cast_for_join'] = (_) async {
        await read.future;
        return FakeBackend.jsonResponse([
          cloudRow(_member('m8', 'BARNARDO', joined: true)),
        ]);
      };
      final renamed = <String>[];
      backend.tables['cast_members'] = (request) {
        if (request.method == 'PATCH') renamed.add(request.url.query);
        return [
          {'id': 'm8'},
        ];
      };
      final app = await rename(tester, 'p-rename-left');
      expect(renamed, isEmpty);
      app.router.go('/');
      await app.settle();
      read.complete();
      await app.settle();
      expect(renamed.single, contains('id=eq.m8'));
      expect(members(app).single.characterName, 'GUARD');
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('says when the cast could not be read', (tester) async {
      backend.rpc['fetch_cast_for_join'] = (_) =>
          FakeBackend.jsonResponse({'message': 'offline'}, 503);
      final app = await rename(tester, 'p-rename-offline');
      // After the offer to undo.
      await tester.pump(const Duration(seconds: 7));
      await app.settle();
      expect(find.textContaining('cast could not be checked'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });
  });

  testWidgets('a contact without phone and email keeps what was typed', (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await open(tester);
    app.router.push('/cast-setup');
    await app.settle();
    final contact = find
        .byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.labelText == 'Phone or email (for invite)',
        )
        .first;
    String typed() => tester.widget<TextField>(contact).controller!.text;
    Future<void> pick(Map<String, String?> person) async {
      pickedContact = person;
      await app.tap(find.byTooltip('Pick from contacts').first);
    }

    await tester.enterText(contact, 'anna@example.org');
    await pick({'name': 'Anna'});
    expect(typed(), 'anna@example.org');
    await pick({'name': 'Anna', 'phone': '555 0100', 'email': 'a@example.org'});
    expect(typed(), '555 0100');
    await pick({'name': 'Ben'});
    expect(typed(), isEmpty, reason: 'the number is not of Ben');
    await app.close();
    await backend.signOut(tester);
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

  group('bulk setup', () {
    Future<ShellApp> openSetup(WidgetTester tester, String organizer) async {
      final app = await open(
        tester,
        organizerId: organizer,
        id: organizer == 'local' ? 'p1' : _productionId,
      );
      app.router.push('/cast-setup');
      await app.settle();
      return app;
    }

    Future<void> save(ShellApp app, String name) async {
      await app.tester.enterText(
        find.widgetWithText(TextField, 'Actor name').first,
        name,
      );
      await app.settle(2);
      await app.tap(find.widgetWithText(FilledButton, 'Save'));
      await app.settle();
    }

    for (final organizer in ['local', FakeBackend.userId]) {
      testWidgets('saving twice adds nobody twice ($organizer)', (
        tester,
      ) async {
        await backend.signIn(tester);
        final app = await openSetup(tester, organizer);
        await save(app, 'Ann');
        if (organizer != 'local') {
          expect(find.text('Send Invites'), findsOneWidget);
          await tester.tapAt(const Offset(200, 60)); // beside the sheet
          await app.settle();
        }
        expect(find.textContaining('0 of 10'), findsOneWidget);
        await save(app, 'Bob');
        if (organizer != 'local') {
          expect(find.text('Bob'), findsWidgets);
          expect(find.text('Ann'), findsNothing);
        }
        expect(members(app).map((m) => m.displayName), ['Ann', 'Bob']);
        expect(members(app).map((m) => m.characterName).toSet(), hasLength(2));
        await app.close();
        await backend.signOut(tester);
      });
    }

    testWidgets('says "still sending" only when it is', (tester) async {
      await backend.signIn(tester);
      serveInvitations();
      final app = await openSetup(tester, FakeBackend.userId);
      await save(app, 'Ann');
      expect(roster, hasLength(1));
      expect(find.textContaining('Still sending'), findsNothing);
      expect(find.text('Send Invites'), findsOneWidget);
      await tester.tapAt(const Offset(200, 60)); // beside the sheet
      await app.settle();

      backend.rpc['create_cast_invitation'] = (_) =>
          throw http.ClientException('no route');
      await save(app, 'Bob');
      expect(find.textContaining('Still sending'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('asks to sign in when the session is gone', (tester) async {
      await backend.signIn(tester);
      final app = await openSetup(tester, FakeBackend.userId);
      await backend.signOut(tester);
      await app.settle();
      await save(app, 'Ann');
      expect(find.textContaining('Sign in to send the'), findsOneWidget);
      expect(find.textContaining('by itself'), findsNothing);
      await app.close();
    });

    testWidgets('hands out no codes before the production is online', (
      tester,
    ) async {
      await backend.signIn(tester);
      backend.rpc['create_production'] = (_) =>
          FakeBackend.jsonResponse({'message': 'offline'}, 503);
      final app = await openSetup(tester, FakeBackend.userId);
      await tester.runAsync(
        () => app.container
            .read(productionsProvider.notifier)
            .addPendingCloudCreation(
              testProduction(
                id: _productionId,
                organizerId: FakeBackend.userId,
                joinCode: 'ABC234',
              ),
            ),
      );
      await app.settle();
      await save(app, 'Ann');
      expect(find.text('Send Invites'), findsNothing);
      expect(find.textContaining('isn\'t online yet'), findsOneWidget);
      expect(members(app).single.displayName, 'Ann');
      await app.close();
      await backend.signOut(tester);
    });
  });

  testWidgets('the shared cast list has the join code once it works', (
    tester,
  ) async {
    await backend.signIn(tester);
    backend.rpc['create_production'] = (_) =>
        FakeBackend.jsonResponse({'message': 'offline'}, 503);
    final app = await open(tester);
    await tester.runAsync(
      () => app.container
          .read(productionsProvider.notifier)
          .addPendingCloudCreation(
            testProduction(
              id: _productionId,
              organizerId: FakeBackend.userId,
              joinCode: 'ABC234',
            ),
          ),
    );
    await app.settle();
    await app.tap(find.byTooltip('Share cast list'));
    expect(sharedTexts.last, contains('Cast List: Hamlet'));
    expect(sharedTexts.last, isNot(contains('ABC234')));

    backend.rpc['create_production'] = (_) => {
      'id': _productionId,
      'join_code': 'ABC234',
    };
    await tester.runAsync(
      () => app.container
          .read(productionCloudCreationProvider.notifier)
          .retry(_productionId),
    );
    await app.settle();
    await app.tap(find.byTooltip('Share cast list'));
    expect(sharedTexts.last, contains('Join Code: ABC234'));
    await app.close();
    await backend.signOut(tester);
  });

  group('members the list of characters does not show', () {
    final others = [
      _member('m1', '', name: 'Kim', joined: true),
      _member('m2', 'YORICK', name: 'Lee', joined: true),
      _member('m3', 'BARNARDO', name: 'Max', joined: true),
      _member('m4', 'BARNARDO', name: 'Noa', joined: true),
    ];

    testWidgets('can be seen, given a part and removed', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester, cast: others);
      expect(find.text('Other members'), findsOneWidget);
      expect(find.text('Kim'), findsOneWidget);
      expect(find.text('No part yet'), findsOneWidget);
      expect(find.text('YORICK is no longer in the script'), findsOneWidget);
      expect(find.text('Also plays BARNARDO'), findsOneWidget);

      // Refused at first.
      backend.tables['cast_members'] = (_) =>
          FakeBackend.jsonResponse({'message': 'boom'}, 500);
      await app.tap(find.text('Give a part').first);
      expect(
        find.widgetWithText(SimpleDialogOption, 'BARNARDO'),
        findsNothing,
        reason: 'taken',
      );
      await app.tap(find.widgetWithText(SimpleDialogOption, 'HORATIO'));
      expect(find.textContaining('Couldn\'t give Kim'), findsOneWidget);
      expect(find.text('No part yet'), findsOneWidget);

      backend.tables['cast_members'] = (_) => [
        {'id': 'm1'},
      ];
      await app.tap(find.text('Give a part').first);
      await app.tap(find.widgetWithText(SimpleDialogOption, 'HORATIO'));
      expect(
        members(app).singleWhere((m) => m.id == 'm1').characterName,
        'HORATIO',
      );
      expect(find.text('No part yet'), findsNothing);

      await app.tap(find.byTooltip('Remove Lee'));
      expect(find.textContaining('lose access'), findsOneWidget);
      await app.tap(find.widgetWithText(FilledButton, 'Remove'));
      expect(members(app).map((m) => m.id), isNot(contains('m2')));
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('an empty entry is hidden from a person with a part', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(
        tester,
        cast: [
          _member('m1', '', name: 'Kim', joined: true),
          _member('m2', 'BARNARDO', name: 'Kim', joined: true),
        ],
      );
      expect(find.text('Other members'), findsNothing);
      await app.tap(find.byTooltip('Remove Kim from role').first);
      expect(find.textContaining('lose access'), findsNothing);
      expect(
        find.textContaining('stay in the cast without a part'),
        findsOneWidget,
      );
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('removing a part the script lost says what is kept', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(
        tester,
        cast: [
          _member('m1', '', name: 'Kim', joined: true),
          _member('m2', '', name: 'Kim', joined: true),
        ],
      );
      await app.tap(find.byTooltip('Remove Kim').first);
      expect(find.textContaining('lose access'), findsNothing);
      expect(find.textContaining('stay in the cast'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('an invitation not sent yet is sent before it gets a part', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(tester);
      backend.rpc['create_cast_invitation'] = (_) =>
          throw http.ClientException('no route');
      await tester.runAsync(
        () => app.container
            .read(castMembersProvider.notifier)
            .savePendingInvitations([_member('m1', 'YORICK', name: 'Lee')]),
      );
      await app.settle();
      await app.tap(find.text('Give a part'));
      await app.tap(find.widgetWithText(SimpleDialogOption, 'HORATIO'));
      expect(find.textContaining('Couldn\'t give Lee'), findsOneWidget);
      expect(members(app).single.characterName, 'YORICK');

      serveInvitations();
      backend.tables['cast_members'] = (_) => [
        for (final row in roster)
          if (row['id'] == 'm1') {'id': 'm1'},
      ];
      await app.tap(find.text('Give a part'));
      await app.tap(find.widgetWithText(SimpleDialogOption, 'HORATIO'));
      expect(roster.single['id'], 'm1');
      expect(members(app).single.characterName, 'HORATIO');
      expect(
        backend.calls.indexWhere((c) => c.startsWith('PATCH cast_members')),
        greaterThan(backend.calls.lastIndexOf('rpc/create_cast_invitation')),
      );
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('are shown to the cast without buttons', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester, organizerId: 'someone-else', cast: others);
      expect(find.text('Kim'), findsOneWidget);
      expect(find.text('Give a part'), findsNothing);
      expect(find.byTooltip('Remove Kim'), findsNothing);
      await app.close();
      await backend.signOut(tester);
    });

    for (final size in [smallPhone, landscapePhone]) {
      testWidgets('fit at 200 % text on $size', (tester) async {
        await backend.signIn(tester);
        final app = await open(tester, cast: others);
        tester.view.physicalSize = size;
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        await app.settle();
        await tester.scrollUntilVisible(find.text('Kim'), 100);
        await app.tap(find.text('Give a part').first);
        expect(app.overflows, isEmpty);
        await app.close();
        await backend.signOut(tester);
      });
    }
  });

  group('voice style and dialect', () {
    Future<ShellApp> openVoices(WidgetTester tester, String organizer) async {
      await backend.signIn(tester);
      final id = 'voices-$organizer';
      await tester.runAsync(
        () => VoiceConfigService.instance.setPreset(id, 'modern_american'),
      );
      final app = await open(tester, organizerId: organizer, id: id);
      app.router.push('/voice-config');
      await app.settle();
      return app;
    }

    for (final organizer in ['local', 'the-director']) {
      testWidgets('stay on this device for $organizer', (tester) async {
        var writes = 0;
        backend.tables['productions'] = (request) {
          if (request.method == 'PATCH') writes++;
          return const <Object?>[]; // no such row, or not theirs
        };
        final app = await openVoices(tester, organizer);
        expect(find.textContaining('syncs to all'), findsNothing);
        await app.tap(find.text('British English'));
        expect(app.container.read(currentProductionProvider)!.locale, 'en-GB');
        await app.tap(find.text('Shakespearean'));
        expect(writes, 0);
        expect(find.textContaining('synced'), findsNothing);
        final (preset, pending) = (await tester.runAsync(() async {
          final voices = VoiceConfigService.instance;
          return (
            await voices.getPreset('voices-$organizer'),
            await voices.getPendingVoiceCloudSync('voices-$organizer'),
          );
        }))!;
        expect(preset.id, 'shakespearean');
        expect(pending, isNull);
        await app.close();
        await backend.signOut(tester);
      });
    }

    testWidgets('chosen before sharing reach the server when shared', (
      tester,
    ) async {
      await backend.signIn(tester);
      final sent = <String>[];
      var refuse = true;
      backend.rpc['create_production'] = (args) => refuse
          ? FakeBackend.jsonResponse({'message': 'offline'}, 503)
          : {'id': args['p_id'], 'join_code': args['p_join_code']};
      backend.tables['productions'] = (request) {
        if (request.method == 'PATCH') sent.add(request.body);
        return [
          {'id': 'chosen'},
        ];
      };
      final app = await open(tester, organizerId: 'local', id: 'chosen');
      final production = app.container
          .read(currentProductionProvider)!
          .copyWith(locale: 'en-GB');
      final voices = VoiceConfigService.instance;
      await tester.runAsync(() async {
        await app.container.read(productionsProvider.notifier).add(production);
        await voices.setPreset('chosen', 'victorian_english');
        await shareLocalProduction(
          tester.element(find.byType(CastManagerScreen)) as WidgetRef,
          production,
        );
      });
      await app.settle();
      expect(sent, isEmpty);
      expect(
        (await tester.runAsync(
          () => voices.getPendingVoiceCloudSync('chosen'),
        ))?.locale,
        'en-GB',
      );

      refuse = false;
      await tester.runAsync(
        () => app.container
            .read(productionCloudCreationProvider.notifier)
            .retry('chosen'),
      );
      await app.settle();
      expect(sent.join(), contains('en-GB'));
      expect(sent.join(), contains('victorian_english'));
      expect(
        await tester.runAsync(() => voices.getPendingVoiceCloudSync('chosen')),
        isNull,
      );
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('sharing replaces an older choice that was never sent', (
      tester,
    ) async {
      await backend.signIn(tester);
      backend.rpc['create_production'] = (args) =>
          FakeBackend.jsonResponse({'message': 'offline'}, 503);
      final app = await open(tester, organizerId: 'local', id: 'older');
      final production = app.container
          .read(currentProductionProvider)!
          .copyWith(locale: 'en-US');
      final voices = VoiceConfigService.instance;
      final pending = await tester.runAsync(() async {
        await app.container.read(productionsProvider.notifier).add(production);
        await voices.markVoiceCloudSyncPending(
          'older',
          presetId: 'victorian_english',
          locale: 'en-GB',
        );
        await shareLocalProduction(
          tester.element(find.byType(CastManagerScreen)) as WidgetRef,
          production,
        );
        return voices.getPendingVoiceCloudSync('older');
      });
      expect(pending?.locale, 'en-US');
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('go to the cast for the organizer', (tester) async {
      final sent = <String>[];
      backend.tables['productions'] = (request) {
        if (request.method == 'PATCH') sent.add(request.body);
        return [
          {'id': 'voices-${FakeBackend.userId}'},
        ];
      };
      final app = await openVoices(tester, FakeBackend.userId);
      expect(find.textContaining('syncs to all'), findsOneWidget);
      await app.tap(find.text('British English'));
      expect(sent, hasLength(2));
      await app.close();
      await backend.signOut(tester);
    });
  });
}
