import 'dart:convert';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/shell_harness.dart';

const _productionId = '22222222-2222-4222-8222-222222222222';
const _organizer = '33333333-3333-4333-8333-333333333333';
const _invite = PendingJoin(code: 'ABC234', characterName: 'OPHELIA');

/// A server holding one production. Claims change its roster.
class _Server {
  _Server({List<String> openRoles = const ['HAMLET', 'OPHELIA']}) {
    roster = [
      for (final (index, name) in openRoles.indexed)
        {
          'id': '44444444-4444-4444-8444-44444444444$index',
          'character_name': name,
          'role': 'actor',
          'is_claimed': false,
        },
    ];
    final backend = FakeBackend.instance;
    backend.rpc['lookup_production_by_join_code'] = (_) => {
      'id': _productionId,
      'title': 'Hamlet at the Park',
      'organizer_id': _organizer,
      'join_code': 'ABC234',
      'created_at': '2026-01-01T00:00:00Z',
      'locale': 'en-US',
    };
    backend.rpc['fetch_cast_for_join'] = (_) => roster;
    backend.rpc['claim_cast_invitation'] = (args) {
      final row = roster.firstWhere((r) => args.values.contains(r['id']));
      row
        ..['is_claimed'] = true
        ..['user_id'] = FakeBackend.userId
        ..['display_name'] = 'Sam'
        ..['joined_at'] = '2026-12-22T00:00:00Z';
      return 'claimed';
    };
    backend.rpc['join_production'] = (args) {
      final row = <String, Object?>{
        'id': '55555555-5555-4555-8555-555555555555',
        'character_name': '',
        'role': 'actor',
        'is_claimed': true,
        'user_id': FakeBackend.userId,
        'display_name': 'Sam',
        'joined_at': '2026-12-22T00:00:00Z',
      };
      roster.add(row);
      return {'id': row['id']};
    };
  }

  late final List<Map<String, Object?>> roster;
}

PendingJoin? _pending(ShellApp app) => app.container.read(pendingJoinProvider);

List<String> _myParts(ShellApp app) => [
  for (final member in app.container.read(castMembersProvider))
    if (member.userId == FakeBackend.userId) member.characterName,
];

Future<void> _enter(ShellApp app, String label, String text) async {
  await app.tester.enterText(find.widgetWithText(TextField, label), text);
  await app.settle(2);
}

void main() {
  final backend = FakeBackend.instance;
  setUpAll(backend.start);
  setUp(backend.reset);

  testWidgets('an invite survives guest mode and creating an account', (
    tester,
  ) async {
    _Server();
    final app = await pumpShell(tester);
    app.container.read(pendingJoinProvider.notifier).state = _invite;
    app.router.push('/join');
    await app.settle();
    expect(_pending(app), _invite);
    expect(find.text('You\'re invited to play OPHELIA'), findsOneWidget);
    expect(find.text('ABC234'), findsOneWidget);

    await app.tap(find.text('Create account or sign in'));
    await app.expectStack('/auth');
    expect(_pending(app)?.code, 'ABC234');
    expect(_pending(app)?.characterName, 'OPHELIA');
    expect(find.text('You\'re invited to play OPHELIA'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Create Account'), findsOneWidget);

    await _enter(app, 'Email', FakeBackend.email);
    await _enter(app, 'Password', 'a long password');
    await app.tap(find.widgetWithText(FilledButton, 'Create Account'));
    await app.settle();
    expect(backend.calls, contains('auth/signup'));
    await app.expectStack(endsWith('/join'));
    expect(find.text('Hamlet at the Park'), findsOneWidget);
    expect(_pending(app), isNull);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a typed code survives signing in', (tester) async {
    _Server();
    final app = await pumpShell(tester);
    app.router.push('/join');
    await app.settle();
    await _enter(app, 'Join code', 'abc234');
    await app.tap(find.text('Create account or sign in'));
    await app.expectStack('/auth');
    expect(find.textContaining('ABC234'), findsOneWidget);

    await app.tap(find.textContaining('Already have an account'));
    await _enter(app, 'Email', FakeBackend.email);
    await _enter(app, 'Password', 'a long password');
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await app.settle();
    await app.expectStack(endsWith('/join'));
    expect(find.text('Hamlet at the Park'), findsOneWidget);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('an invite is kept when the lookup cannot reach the server', (
    tester,
  ) async {
    _Server();
    final lookup = backend.rpc['lookup_production_by_join_code']!;
    backend.rpc['lookup_production_by_join_code'] = (_) =>
        throw http.ClientException('no route');
    await backend.signIn(tester);
    final app = await pumpShell(tester);
    app.container.read(pendingJoinProvider.notifier).state = _invite;
    app.router.push('/join');
    await app.settle();
    expect(find.textContaining('Check your connection'), findsOneWidget);
    expect(find.textContaining('no route'), findsNothing);
    expect(_pending(app), _invite);

    backend.rpc['lookup_production_by_join_code'] = lookup;
    await app.tap(find.text('Find Production'));
    expect(find.text('Hamlet at the Park'), findsOneWidget);
    expect(_pending(app), isNull);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a wrong code says so and is not kept', (tester) async {
    backend.rpc['lookup_production_by_join_code'] = (_) => null;
    await backend.signIn(tester);
    final app = await pumpShell(tester);
    app.container.read(pendingJoinProvider.notifier).state = _invite;
    app.router.push('/join');
    await app.settle();
    expect(find.textContaining('No production has the code'), findsOneWidget);
    expect(find.textContaining('signed in:'), findsNothing);
    expect(_pending(app), isNull);
    await app.close();
    await backend.signOut(tester);
  });

  Future<ShellApp> lookUp(WidgetTester tester) async {
    await backend.signIn(tester);
    final app = await pumpShell(
      tester,
      production: testProduction(),
      script: demoScript(),
      character: 'HORATIO',
    );
    app.router.push('/join');
    await app.settle();
    await _enter(app, 'Join code', 'ABC234');
    await app.tap(find.text('Find Production'));
    return app;
  }

  testWidgets('a role has to be chosen before joining', (tester) async {
    _Server();
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    expect(find.textContaining('Pick your character, or'), findsOneWidget);
    expect(backend.calls, isNot(contains('rpc/claim_cast_invitation')));
    expect(backend.calls, isNot(contains('rpc/join_production')));

    await app.tap(find.text('Join without a character'));
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.settle();
    expect(backend.calls, contains('rpc/join_production'));
    await app.expectStack('/ > /production');
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('one person can take two parts', (tester) async {
    _Server();
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    await app.tap(find.widgetWithText(CheckboxListTile, 'HAMLET'));
    await app.tap(find.widgetWithText(CheckboxListTile, 'OPHELIA'));
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.settle();
    expect(_myParts(app), unorderedEquals(['HAMLET', 'OPHELIA']));
    await app.expectStack('/ > /production');
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('an older server that allows one part still lets you in', (
    tester,
  ) async {
    _Server();
    final claim = backend.rpc['claim_cast_invitation']!;
    var claims = 0;
    backend.rpc['claim_cast_invitation'] = (args) => ++claims == 1
        ? claim(args)
        : FakeBackend.jsonResponse({
            'code': '23505',
            'message': 'duplicate key value violates unique constraint',
          }, 409);
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    await app.tap(find.widgetWithText(CheckboxListTile, 'HAMLET'));
    await app.tap(find.widgetWithText(CheckboxListTile, 'OPHELIA'));
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.settle();
    await app.expectStack('/ > /production');
    expect(_myParts(app), ['HAMLET']);
    expect(find.textContaining('OPHELIA couldn\'t be added'), findsOneWidget);
    expect(find.textContaining('duplicate key'), findsNothing);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('no roles yet is explained, and the old script is gone', (
    tester,
  ) async {
    _Server(openRoles: const []);
    final app = await lookUp(tester);
    expect(
      find.text('Your director hasn\'t assigned roles yet.'),
      findsOneWidget,
    );
    await _enter(app, 'Your name', 'Sam');
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.settle();
    // The production that was open before must not lend its script to this one.
    expect(app.container.read(currentProductionProvider)?.id, _productionId);
    expect(app.container.read(currentScriptProvider), isNull);
    expect(app.container.read(rehearsalCharacterProvider), isNull);
    expect(find.textContaining('hasn\'t added the script'), findsOneWidget);

    await app.tap(find.byIcon(Icons.close).first);
    await app.expectStack('/');
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a failed script download is not called "no script yet"', (
    tester,
  ) async {
    _Server(openRoles: const []);
    backend.tables['script_lines'] = (_) =>
        FakeBackend.jsonResponse({'message': 'boom'}, 500);
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.settle();
    await app.expectStack('/ > /production');
    expect(find.text('Couldn\'t load the script'), findsOneWidget);
    expect(find.textContaining('hasn\'t added the script'), findsNothing);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a taken part is named and the list is refreshed', (
    tester,
  ) async {
    final server = _Server();
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    await app.tap(find.widgetWithText(CheckboxListTile, 'HAMLET'));
    backend.rpc['claim_cast_invitation'] = (_) {
      server.roster.first['is_claimed'] = true;
      return 'already_claimed';
    };
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    expect(
      find.textContaining('Someone else has taken HAMLET'),
      findsOneWidget,
    );
    expect(find.widgetWithText(CheckboxListTile, 'HAMLET'), findsNothing);
    expect(SupabaseService.instance.isSignedIn, isTrue);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('a part is ours when only the answer got lost', (tester) async {
    _Server();
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    final claim = backend.rpc['claim_cast_invitation']!;
    backend.rpc['claim_cast_invitation'] = (args) {
      claim(args);
      return FakeBackend.jsonResponse({'message': 'timeout'}, 504);
    };
    await app.tap(find.widgetWithText(CheckboxListTile, 'HAMLET'));
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.expectStack('/ > /production');
    expect(_myParts(app), ['HAMLET']);
    expect(find.textContaining('taken'), findsNothing);
    expect(find.textContaining('couldn\'t be added'), findsNothing);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('one lost answer among two parts is not called a failure', (
    tester,
  ) async {
    _Server();
    final app = await lookUp(tester);
    await _enter(app, 'Your name', 'Sam');
    final claim = backend.rpc['claim_cast_invitation']!;
    var claims = 0;
    backend.rpc['claim_cast_invitation'] = (args) {
      final answer = claim(args);
      return claims++ == 0
          ? FakeBackend.jsonResponse({'message': 'timeout'}, 504)
          : answer;
    };
    await app.tap(find.widgetWithText(CheckboxListTile, 'HAMLET'));
    await app.tap(find.widgetWithText(CheckboxListTile, 'OPHELIA'));
    await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
    await app.expectStack('/ > /production');
    expect(_myParts(app), unorderedEquals(['HAMLET', 'OPHELIA']));
    expect(find.textContaining('couldn\'t be added'), findsNothing);
    await app.close();
    await backend.signOut(tester);
  });

  group('a primary and an understudy place for one character', () {
    Future<ShellApp> follow(WidgetTester tester, String link) async {
      final server = _Server(openRoles: const ['OPHELIA', 'OPHELIA']);
      server.roster.last['role'] = 'understudy';
      await backend.signIn(tester);
      final app = await pumpShell(tester);
      app.container.read(pendingJoinProvider.notifier).state =
          PendingJoin.fromUri(Uri.parse(link));
      app.router.push('/join');
      await app.settle();
      return app;
    }

    List<bool?> ticks(WidgetTester tester) => [
      for (final tile in tester.widgetList<CheckboxListTile>(
        find.widgetWithText(CheckboxListTile, 'OPHELIA'),
      ))
        tile.value,
    ];

    testWidgets('an older link asks which', (tester) async {
      final app = await follow(
        tester,
        'castcircle://join?code=ABC234&char=OPHELIA&name=Sam',
      );
      expect(ticks(tester), [false, false]);
      expect(find.textContaining('Tick the one you were'), findsOneWidget);
      expect(find.textContaining('Understudy'), findsOneWidget);
      expect(find.text('You were invited for this role'), findsNothing);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('a new link picks the right one', (tester) async {
      var app = await follow(
        tester,
        'castcircle://join?code=ABC234&char=OPHELIA&name=Sam&role=understudy',
      );
      expect(ticks(tester), [false, true]);
      expect(find.textContaining('Tick the one you were'), findsNothing);
      expect(
        find.text('Understudy. You were invited for this role'),
        findsOneWidget,
      );
      await app.close();
      await backend.signOut(tester);

      app = await follow(
        tester,
        'castcircle://join?code=ABC234&char=OPHELIA&name=Sam&role=actor',
      );
      expect(ticks(tester), [true, false]);
      expect(find.text('Understudy'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('a taken place does not turn into the other one', (
      tester,
    ) async {
      final app = await follow(
        tester,
        'castcircle://join?code=ABC234&char=OPHELIA&name=Sam',
      );
      await app.tap(find.widgetWithText(CheckboxListTile, 'Primary'));
      backend.rpc['claim_cast_invitation'] = (_) {
        backend.rpc['fetch_cast_for_join'] = (_) => [
          {
            'id': '44444444-4444-4444-8444-444444444441',
            'character_name': 'OPHELIA',
            'role': 'understudy',
            'is_claimed': false,
          },
        ];
        return 'already_claimed';
      };
      await app.tap(find.widgetWithText(FilledButton, 'Join Production'));
      expect(ticks(tester), [false]);
      expect(find.text('Understudy'), findsOneWidget);
      await app.close();
      await backend.signOut(tester);
    });
  });

  test('a link keeps its role only when it is one', () {
    PendingJoin parse(String role) => PendingJoin.fromUri(
      Uri.parse('castcircle://join?code=ABC234&char=OPHELIA&role=$role'),
    )!;
    expect(parse('understudy').toMap()['role'], 'understudy');
    expect(parse('actor').toMap()['role'], 'actor');
    expect(parse('organizer').toMap(), isNot(contains('role')));
    expect(parse('nonsense').toMap(), isNot(contains('role')));
  });

  group('an invite opened over unfinished work', () {
    Future<ShellApp> openOver(WidgetTester tester, String page) async {
      final app = await pumpShell(
        tester,
        production: testProduction(),
        script: demoScript(),
        character: 'HAMLET',
      );
      app.router.push(page);
      await app.settle();
      app.container.read(pendingJoinProvider.notifier).state = _invite;
      app.router.push('/join');
      await app.settle();
      await app.expectStack('/ > $page > /join');
      return app;
    }

    for (final (page, name) in [
      ('/rehearsal', 'A rehearsal'),
      ('/import', 'A script import'),
      ('/editor', 'The script editor'),
    ]) {
      testWidgets('joining asks before it closes $page', (tester) async {
        _Server();
        await backend.signIn(tester);
        final app = await openOver(tester, page);
        await _enter(app, 'Your name', 'Sam');
        await app.tap(find.text('Join Production').last);
        expect(find.text('$name is still open'), findsOneWidget);
        expect(backend.calls, isNot(contains('rpc/claim_cast_invitation')));

        await app.tap(find.text('Go back'));
        await app.expectStack('/ > $page');
        expect(_pending(app)?.toMap(), {
          'code': 'ABC234',
          'char': 'OPHELIA',
          'name': 'Sam',
        });
        expect(
          app.container.read(currentProductionProvider)?.id,
          isNot(_productionId),
        );

        // The invite is still there, and closing the page is possible too.
        app.router.push('/join');
        await app.settle();
        await app.tap(find.text('Join Production').last);
        await app.tap(find.text('Close it and go on'));
        await app.expectStack('/ > /production');
        expect(_myParts(app), ['OPHELIA']);
        await app.close();
        await backend.signOut(tester);
      });
    }

    testWidgets('signing in for it asks as well', (tester) async {
      _Server();
      final app = await openOver(tester, '/rehearsal');
      await app.tap(find.text('Create account or sign in'));
      expect(find.text('A rehearsal is still open'), findsOneWidget);
      await app.tap(find.text('Go back'));
      await app.expectStack('/ > /rehearsal');
      expect(_pending(app)?.code, 'ABC234');
      await app.close();
    });

    testWidgets('a session that arrives late leaves it open', (tester) async {
      _Server();
      final app = await openOver(tester, '/rehearsal');
      await backend.signIn(tester);
      await app.settle();
      expect(app.stack, '/ > /rehearsal > /join');
      await app.close();
      await backend.signOut(tester);
    });
  });

  group('after a restart', () {
    /// What is on the device now, for the next [pumpShell].
    Map<String, Object> saved(ShellApp app) => {
      for (final key in app.preferences.getKeys())
        key: app.preferences.get(key)!,
    };

    /// Someone follows [_invite], then the app is closed.
    Future<Map<String, Object>> receiveAndClose(WidgetTester tester) async {
      final app = await pumpShell(tester);
      app.container
          .read(pendingJoinProvider.notifier)
          .state = PendingJoin.fromUri(
        Uri.parse(
          'castcircle://join?code=ABC234&char=OPHELIA&name=Sam'
          '&role=understudy',
        ),
      );
      await app.settle();
      final prefs = saved(app);
      await app.close();
      return prefs;
    }

    testWidgets('an invite is still there', (tester) async {
      final prefs = await receiveAndClose(tester);
      final app = await pumpShell(tester, passedAuthGate: false, prefs: prefs);
      await app.expectStack('/auth');
      expect(_pending(app)?.toMap(), {
        'code': 'ABC234',
        'char': 'OPHELIA',
        'name': 'Sam',
        'role': 'understudy',
      });
      expect(find.textContaining('kept your code: ABC234'), findsOneWidget);

      await app.tap(find.byTooltip('Remove invite'));
      expect(_pending(app), isNull);
      expect(find.textContaining('kept your code'), findsNothing);
      final after = saved(app);
      await app.close();

      final again = await pumpShell(tester, prefs: after);
      expect(_pending(again), isNull);
      await again.close();
    });

    testWidgets('the join screen has it, and can remove it', (tester) async {
      final prefs = await receiveAndClose(tester);
      final app = await pumpShell(tester, prefs: prefs);
      app.router.push('/join');
      await app.settle();
      expect(find.text('ABC234'), findsOneWidget);
      await app.tap(find.text('Remove this invite'));
      expect(find.text('ABC234'), findsNothing);
      expect(_pending(app), isNull);
      expect(find.textContaining('OPHELIA'), findsNothing);
      await app.close();
    });

    testWidgets('an old invite is forgotten', (tester) async {
      final prefs = await receiveAndClose(tester);
      Map<String, Object> aged(int days) {
        final stored =
            jsonDecode(prefs['pending_join']! as String)
                as Map<String, dynamic>;
        stored['savedAt'] = DateTime.now()
            .subtract(Duration(days: days))
            .toIso8601String();
        return {...prefs, 'pending_join': jsonEncode(stored)};
      }

      final old = await pumpShell(tester, prefs: aged(15));
      expect(_pending(old), isNull);
      await old.close();
      final recent = await pumpShell(tester, prefs: aged(13));
      expect(_pending(recent)?.code, 'ABC234');
      // Reading it does not make it last longer.
      final again = jsonDecode(saved(recent)['pending_join']! as String) as Map;
      expect(
        DateTime.parse(again['savedAt'] as String),
        predicate<DateTime>(
          (at) => DateTime.now().difference(at) > const Duration(days: 12),
        ),
      );
      await recent.close();
    });

    testWidgets('something unreadable is ignored', (tester) async {
      for (final stored in ['', '{', '[]', '{"link":7}']) {
        final app = await pumpShell(tester, prefs: {'pending_join': stored});
        expect(_pending(app), isNull);
        expect(app.errors, isEmpty);
        await app.close();
      }
    });

    testWidgets('a link that opens the app wins', (tester) async {
      final prefs = await receiveAndClose(tester);
      DeepLinkService.instance.latestPendingJoin = const PendingJoin(
        code: 'NEW567',
      );
      addTearDown(DeepLinkService.instance.clearPending);
      final app = await pumpShell(tester, prefs: prefs);
      await app.settle();
      expect(_pending(app)?.code, 'NEW567');
      expect('${saved(app)}', contains('NEW567'));
      expect('${saved(app)}', isNot(contains('ABC234')));
      await app.close();
    });

    testWidgets('a used invite does not come back', (tester) async {
      _Server();
      final prefs = await receiveAndClose(tester);
      await backend.signIn(tester);
      final app = await pumpShell(tester, prefs: prefs);
      await app.expectStack('/join');
      expect(find.text('Hamlet at the Park'), findsOneWidget);
      expect('${saved(app)}', isNot(contains('ABC234')));
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('signing out takes the invite with it', (tester) async {
      final prefs = await receiveAndClose(tester);
      final app = await pumpShell(tester, prefs: prefs);
      expect(_pending(app)?.code, 'ABC234');
      final ref = tester.element(find.byType(CastCircleApp)) as WidgetRef;
      await tester.runAsync(() => teardownAccountState(ref));
      await app.settle();
      expect('${saved(app)}', isNot(contains('ABC234')));
      await app.close();
    });
  });
}
