import 'dart:async';

import 'package:castcircle/data/services/account_deletion_service.dart';
import 'package:castcircle/features/auth/auth_screen.dart';
import 'package:castcircle/features/settings/account_deletion_flow.dart';
import 'package:castcircle/features/settings/delete_account_screen.dart';
import 'package:castcircle/features/settings/settings_screen.dart';
import 'package:castcircle/main.dart' show sharedPreferencesProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class _FakeBackend implements AccountDeletionBackend {
  _FakeBackend({this.owned = const []});

  List<OwnedProduction> owned;
  Object? ownedError;
  Object? deleteError;
  bool accountExists_ = true;
  int deleteCalls = 0;

  /// Recordings the Storage API will not remove.
  List<String> stuck = const [];

  /// When set, the delete request waits for it — a slow server.
  Completer<void>? gate;

  @override
  String? get userId => 'user-1';

  @override
  Future<List<OwnedProduction>> ownedProductions() async {
    if (ownedError != null) throw ownedError!;
    return owned;
  }

  @override
  Future<List<String>> deleteAccount() async {
    deleteCalls++;
    await gate?.future;
    if (deleteError != null) throw deleteError!;
    accountExists_ = false;
    return stuck;
  }

  @override
  Future<void> removeObjects(List<String> names) async {}

  @override
  Future<List<String>> confirmRemoved() async => stuck;

  @override
  Future<bool?> accountExists() async => accountExists_;
}

class _Harness {
  late SharedPreferences preferences;
  late GoRouter router;
  final finalized = <String>[];

  /// The marker as the cleanup found it: proof it was written before the
  /// delete request, which is what makes an interrupted deletion resumable.
  String? markerAtFinalize;
  bool deviceCleared = true;
  List<OwnedProduction> localOnly = const [];

  String get location => router.routerDelegate.currentConfiguration.uri.path;
}

const _refused = PostgrestException(message: 'no', code: '23503');

Future<_Harness> _pump(
  WidgetTester tester,
  _FakeBackend backend, {
  Size size = const Size(400, 1000),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final harness = _Harness();
  SharedPreferences.setMockInitialValues({});
  harness.preferences = await SharedPreferences.getInstance();
  harness.router = GoRouter(
    initialLocation: '/settings',
    routes: [
      GoRoute(
        path: '/settings',
        builder: (context, state) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => context.push('/delete-account'),
              child: const Text('OPEN'),
            ),
          ),
        ),
      ),
      GoRoute(
        path: '/delete-account',
        builder: (context, state) => DeleteAccountScreen(
          service: AccountDeletionService.forTesting(backend),
          email: 'actor@example.com',
          localProductions: (onServer) async => harness.localOnly,
          finalize: (container, {required userId}) async {
            harness.finalized.add(userId);
            harness.markerAtFinalize = harness.preferences.getString(
              accountDeletionMarkerKey,
            );
            return harness.deviceCleared;
          },
        ),
      ),
      GoRoute(
        path: '/feedback',
        builder: (context, state) =>
            const Scaffold(body: Text('FEEDBACK SCREEN')),
      ),
      GoRoute(
        path: '/join',
        builder: (context, state) => const Scaffold(body: Text('JOIN SCREEN')),
      ),
      GoRoute(
        path: '/auth',
        builder: (context, state) =>
            const Scaffold(body: Text('SIGN-IN SCREEN')),
      ),
    ],
  );
  addTearDown(harness.router.dispose);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(harness.preferences),
      ],
      child: MaterialApp.router(
        routerConfig: harness.router,
        theme: ThemeData.dark(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
      ),
    ),
  );
  await tester.tap(find.text('OPEN'));
  await tester.pumpAndSettle();
  return harness;
}

// By key: FilledButton.icon builds a private subclass.
final _submit = find.byKey(const Key('delete-account-submit'));
final _confirm = find.byKey(const Key('delete-account-confirm'));

bool _enabled(WidgetTester tester) =>
    tester.widget<ButtonStyleButton>(_submit).onPressed != null;

Future<void> _typeDelete(WidgetTester tester) async {
  await tester.enterText(_confirm, 'DELETE');
  await tester.pumpAndSettle();
}

Future<void> _tapSubmit(WidgetTester tester) async {
  await tester.ensureVisible(_submit);
  await tester.pumpAndSettle();
  await tester.tap(_submit);
  await tester.pumpAndSettle();
}

/// The "deleted" toast dismisses itself on a timer; let it, so no timer
/// outlives the test.
Future<void> _letToastExpire(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 9));
  await tester.pumpAndSettle();
}

void main() {
  group('what the user is shown', () {
    testWidgets('the account and every production that goes with it', (
      tester,
    ) async {
      await _pump(
        tester,
        _FakeBackend(
          owned: const [
            OwnedProduction(id: 'p1', title: 'Hamlet'),
            OwnedProduction(id: 'p2', title: ''),
          ],
        ),
      );

      expect(find.textContaining('actor@example.com'), findsOneWidget);
      expect(find.text('You organize 2 productions:'), findsOneWidget);
      expect(find.text('“Hamlet”'), findsOneWidget);
      expect(find.text('“Untitled”'), findsOneWidget);
      expect(find.textContaining('for the whole cast'), findsOneWidget);
      expect(find.text('This can’t be undone.'), findsOneWidget);
    });

    testWidgets('that it organizes nothing', (tester) async {
      await _pump(tester, _FakeBackend());

      expect(find.text('You don’t organize any productions.'), findsOneWidget);
      expect(find.byKey(const Key('delete-account-local-only')), findsNothing);
    });

    testWidgets('productions that exist only on this device, by name', (
      tester,
    ) async {
      final backend = _FakeBackend();
      final harness = await _pump(tester, backend);
      harness.localOnly = const [
        OwnedProduction(id: 'local-1', title: 'Our Town'),
      ];
      // Reload with the local list in place.
      harness.router.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('OPEN'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('delete-account-local-only')),
        findsOneWidget,
      );
      expect(find.text('“Our Town”'), findsOneWidget);
      expect(find.textContaining('only copy'), findsOneWidget);
      // Not "you don't organize any productions" with no qualifier.
      expect(find.text('You don’t organize any productions.'), findsNothing);
    });
  });

  testWidgets('the button stays off until DELETE is typed', (tester) async {
    final backend = _FakeBackend();
    await _pump(tester, backend);

    expect(_enabled(tester), isFalse);
    await tester.enterText(_confirm, 'DELET');
    await tester.pump();
    expect(_enabled(tester), isFalse);
    await tester.enterText(_confirm, 'delete my account');
    await tester.pump();
    expect(_enabled(tester), isFalse);

    await tester.enterText(_confirm, ' delete ');
    await tester.pump();
    expect(_enabled(tester), isTrue);
    expect(backend.deleteCalls, 0);
  });

  group('when the server deletes the account', () {
    testWidgets('the device is cleared and the app returns to sign-in', (
      tester,
    ) async {
      final backend = _FakeBackend();
      final harness = await _pump(tester, backend);

      await _typeDelete(tester);
      await _tapSubmit(tester);

      expect(backend.accountExists_, isFalse);
      expect(harness.finalized, ['user-1']);
      expect(harness.markerAtFinalize, 'user-1');
      expect(harness.location, '/auth');
      expect(find.text('SIGN-IN SCREEN'), findsOneWidget);
      expect(find.text('Your account was deleted.'), findsOneWidget);
      await _letToastExpire(tester);
    });

    testWidgets('it still finishes when another screen was pushed on top '
        'while the server was working', (tester) async {
      final backend = _FakeBackend()..gate = Completer<void>();
      final harness = await _pump(tester, backend);

      await _typeDelete(tester);
      await tester.ensureVisible(_submit);
      await tester.pumpAndSettle();
      await tester.tap(_submit);
      await tester.pump();
      // An invite link arrives mid-deletion (app.dart pushes /join).
      harness.router.push('/join');
      await tester.pumpAndSettle();
      expect(find.text('JOIN SCREEN'), findsOneWidget);

      backend.gate!.complete();
      await tester.pumpAndSettle();

      expect(harness.finalized, ['user-1']);
      expect(harness.location, '/auth');
      expect(find.text('JOIN SCREEN'), findsNothing);
      await _letToastExpire(tester);
    });

    testWidgets('it still finishes when the screen itself was replaced', (
      tester,
    ) async {
      final backend = _FakeBackend()..gate = Completer<void>();
      final harness = await _pump(tester, backend);

      await _typeDelete(tester);
      await tester.ensureVisible(_submit);
      await tester.pumpAndSettle();
      await tester.tap(_submit);
      await tester.pump();
      harness.router.go('/settings');
      await tester.pumpAndSettle();
      expect(find.byType(DeleteAccountScreen), findsNothing);

      backend.gate!.complete();
      await tester.pumpAndSettle();

      expect(harness.finalized, ['user-1']);
      expect(harness.location, '/auth');
      await _letToastExpire(tester);
    });

    testWidgets('recordings the server still holds are admitted to', (
      tester,
    ) async {
      final backend = _FakeBackend()..stuck = const ['p1/a/1.m4a'];
      await _pump(tester, backend);

      await _typeDelete(tester);
      await _tapSubmit(tester);

      expect(
        find.textContaining('Some recordings are still being removed'),
        findsOneWidget,
      );
      await _letToastExpire(tester);
    });

    testWidgets('files left on the device are admitted to', (tester) async {
      final backend = _FakeBackend();
      final harness = await _pump(tester, backend);
      harness.deviceCleared = false;

      await _typeDelete(tester);
      await _tapSubmit(tester);

      expect(
        find.textContaining("some files on this device couldn't be removed"),
        findsOneWidget,
      );
      await _letToastExpire(tester);
    });

    testWidgets('the back gesture is held while it is in flight', (
      tester,
    ) async {
      final backend = _FakeBackend()..gate = Completer<void>();
      final harness = await _pump(tester, backend);

      await _typeDelete(tester);
      await tester.ensureVisible(_submit);
      await tester.pumpAndSettle();
      await tester.tap(_submit);
      await tester.pump();
      expect(find.text('Deleting…'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byType(DeleteAccountScreen), findsOneWidget);

      backend.gate!.complete();
      await tester.pumpAndSettle();
      expect(harness.location, '/auth');
      await _letToastExpire(tester);
    });
  });

  testWidgets('backing out deletes nothing', (tester) async {
    final backend = _FakeBackend();
    final harness = await _pump(tester, backend);

    await _typeDelete(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(harness.location, '/settings');
    expect(backend.deleteCalls, 0);
    expect(harness.finalized, isEmpty);
    expect(harness.preferences.containsKey(accountDeletionMarkerKey), isFalse);
  });

  group('when the account is not deleted', () {
    testWidgets('a refusal stays on screen, says nothing was deleted, and '
        'leaves the device alone', (tester) async {
      final backend = _FakeBackend()..deleteError = _refused;
      final harness = await _pump(tester, backend);

      await _typeDelete(tester);
      await _tapSubmit(tester);

      expect(find.byType(DeleteAccountScreen), findsOneWidget);
      expect(find.text('Account not deleted'), findsOneWidget);
      expect(find.textContaining('Nothing was deleted'), findsOneWidget);
      // What that sentence claims.
      expect(backend.accountExists_, isTrue);
      expect(harness.finalized, isEmpty);
      // Settled: nothing for the next launch to look into.
      expect(
        harness.preferences.containsKey(accountDeletionMarkerKey),
        isFalse,
      );

      backend.deleteError = null;
      await _tapSubmit(tester);

      expect(backend.accountExists_, isFalse);
      expect(harness.location, '/auth');
      await _letToastExpire(tester);
    });

    testWidgets('an unanswered request is called unconfirmed, and is left '
        'for the next launch to settle', (tester) async {
      final backend = _FakeBackend()..deleteError = TimeoutException('slow');
      final harness = await _pump(tester, backend);

      await _typeDelete(tester);
      await _tapSubmit(tester);

      expect(find.text('Account not deleted'), findsNothing);
      expect(find.text('Couldn’t confirm'), findsOneWidget);
      expect(find.textContaining('Nothing was deleted'), findsNothing);
      expect(find.textContaining('trying again is safe'), findsOneWidget);
      expect(harness.finalized, isEmpty);
      expect(harness.preferences.getString(accountDeletionMarkerKey), 'user-1');
    });

    testWidgets('there is a way to report it', (tester) async {
      final backend = _FakeBackend()..deleteError = _refused;
      await _pump(tester, backend);
      await _typeDelete(tester);
      await _tapSubmit(tester);

      final report = find.byKey(const Key('delete-account-feedback'));
      await tester.ensureVisible(report);
      await tester.pumpAndSettle();
      await tester.tap(report);
      await tester.pumpAndSettle();

      expect(find.text('FEEDBACK SCREEN'), findsOneWidget);
    });
  });

  testWidgets('if the productions cannot be checked, deleting is blocked '
      'until they can', (tester) async {
    final backend = _FakeBackend(
      owned: const [OwnedProduction(id: 'p1', title: 'Hamlet')],
    )..ownedError = TimeoutException('offline');
    await _pump(tester, backend);

    expect(find.byKey(const Key('delete-account-load-failed')), findsOneWidget);
    await _typeDelete(tester);
    expect(_enabled(tester), isFalse);

    backend.ownedError = null;
    await tester.ensureVisible(find.text('Try again'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(find.text('“Hamlet”'), findsOneWidget);
    expect(_enabled(tester), isTrue);
  });

  testWidgets('a production that appeared since the screen opened is shown '
      'before anything is deleted', (tester) async {
    final backend = _FakeBackend(
      owned: const [OwnedProduction(id: 'p1', title: 'Hamlet')],
    );
    final harness = await _pump(tester, backend);
    await _typeDelete(tester);

    // Created on another device in the meantime.
    backend.owned = const [
      OwnedProduction(id: 'p1', title: 'Hamlet'),
      OwnedProduction(id: 'p2', title: 'Macbeth'),
    ];
    await _tapSubmit(tester);

    expect(backend.deleteCalls, 0);
    expect(
      find.byKey(const Key('delete-account-list-changed')),
      findsOneWidget,
    );
    expect(find.text('“Macbeth”'), findsOneWidget);
    expect(find.byType(DeleteAccountScreen), findsOneWidget);

    await _tapSubmit(tester);

    expect(backend.deleteCalls, 1);
    expect(harness.location, '/auth');
    await _letToastExpire(tester);
  });

  testWidgets('fits a small phone at a large text size', (tester) async {
    final backend = _FakeBackend(
      owned: const [
        OwnedProduction(
          id: 'p1',
          title: 'A Midsummer Night’s Dream (Spring Community Tour)',
        ),
      ],
    )..deleteError = _refused;
    final harness = await _pump(
      tester,
      backend,
      size: const Size(320, 568),
      textScale: 1.6,
    );
    harness.localOnly = const [OwnedProduction(id: 'l1', title: 'Our Town')];
    await _typeDelete(tester);
    await _tapSubmit(tester);

    // Any overflow has already failed the test.
    expect(find.byType(DeleteAccountScreen), findsOneWidget);
  });

  group('Settings', () {
    Future<void> pumpSettings(
      WidgetTester tester, {
      required bool hasAccount,
    }) async {
      tester.view.physicalSize = const Size(400, 4000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(preferences),
            // What "Continue without account" really leaves behind: the
            // gate flag is true for a guest too.
            authStateProvider.overrideWith((ref) => true),
            hasAccountProvider.overrideWithValue(hasAccount),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('offers Delete Account to a signed-in user', (tester) async {
      await pumpSettings(tester, hasAccount: true);

      expect(find.byKey(const Key('settings-delete-account')), findsOneWidget);
      expect(find.text('Sign Out'), findsOneWidget);
    });

    testWidgets('a guest past the gate has no account to delete', (
      tester,
    ) async {
      await pumpSettings(tester, hasAccount: false);

      expect(find.byKey(const Key('settings-delete-account')), findsNothing);
      expect(find.text('Sign Out'), findsOneWidget);
    });

    testWidgets('without a session, a guest is not offered it', (tester) async {
      // No override of hasAccountProvider: the real one, with no Supabase
      // session in this process, as for a guest.
      tester.view.physicalSize = const Size(400, 4000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(preferences),
            authStateProvider.overrideWith((ref) => true),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('settings-delete-account')), findsNothing);
    });
  });
}
