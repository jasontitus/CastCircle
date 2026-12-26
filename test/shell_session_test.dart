import 'dart:async';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/services/account_deletion_service.dart';
import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'package:castcircle/features/settings/account_deletion_flow.dart';
import 'package:castcircle/features/settings/delete_account_screen.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/shell_harness.dart';

const _productionId = '22222222-2222-4222-8222-222222222222';
final _signedOut = find.textContaining('You\'ve been signed out');

/// The server ends the session: the client sends the same event for a refused
/// refresh token as for this call.
void main() {
  final backend = FakeBackend.instance;
  setUpAll(backend.start);
  setUp(backend.reset);

  Future<ShellApp> open(WidgetTester tester, {double textScale = 1}) async {
    await backend.signIn(tester);
    final app = await pumpShell(tester, textScale: textScale);
    await app.settle();
    await tester.runAsync(
      () => app.container
          .read(productionsProvider.notifier)
          .add(
            testProduction(
              id: _productionId,
              title: 'My Play',
              organizerId: FakeBackend.userId,
            ),
          ),
    );
    await app.settle();
    expect(find.text('My Play'), findsOneWidget);
    return app;
  }

  testWidgets('a session the server ended leads to sign-in, not to an empty '
      'home', (tester) async {
    final app = await open(tester);
    await backend.signOut(tester);
    await app.expectStack('/auth');
    await app.settle();
    expect(_signedOut, findsOneWidget);
    expect(find.text('No productions yet'), findsNothing);

    await tester.enterText(
      find.widgetWithText(TextField, 'Email'),
      FakeBackend.email,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'a long password',
    );
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await app.expectStack('/');
    await app.settle();
    expect(find.text('My Play'), findsOneWidget);
    expect(app.errors, isEmpty);

    // The explanation does not come back.
    app.container.read(authGatePassedProvider.notifier).state = false;
    app.router.go('/auth');
    await app.settle();
    expect(_signedOut, findsNothing);
    await app.close();
    await backend.signOut(tester);
  });

  testWidgets('going on without an account clears the explanation', (
    tester,
  ) async {
    final app = await open(tester);
    app.container.read(pendingJoinProvider.notifier).state = const PendingJoin(
      code: 'ABC234',
    );
    await backend.signOut(tester);
    await app.expectStack('/auth');
    await app.settle();
    expect(_signedOut, findsOneWidget);
    expect(find.textContaining('ABC234'), findsOneWidget);
    await app.tap(find.text('Continue without account'));
    await app.expectStack('/');
    expect(find.text('My Play'), findsNothing);
    expect(
      app.container.read(activeAccountNamespaceProvider),
      isNot(FakeBackend.userId),
    );
    await app.close();
  });

  for (final page in ['/rehearsal', '/editor', '/cast-setup']) {
    testWidgets('$page stays open until the person leaves it', (tester) async {
      final app = await open(tester);
      app.container.read(currentProductionProvider.notifier).state =
          testProduction(id: _productionId, organizerId: FakeBackend.userId);
      app.container.read(currentScriptProvider.notifier).state = demoScript();
      app.container.read(rehearsalCharacterProvider.notifier).state = 'HAMLET';
      app.router.push(page);
      await app.settle();
      await backend.signOut(tester);
      await app.settle(20);
      expect(app.stack, '/ > $page');
      // What is saved now still belongs to the account.
      expect(
        app.container.read(activeAccountNamespaceProvider),
        FakeBackend.userId,
      );

      app.router.pop();
      await app.settle(10);
      await app.expectStack('/auth');
      expect(_signedOut, findsOneWidget);
      expect(app.errors, isEmpty);
      await app.close();
    });
  }

  for (final (name, size) in [
    ('small phone', smallPhone),
    ('landscape', landscapePhone),
  ]) {
    testWidgets('the explanation fits at 200 % text: $name', (tester) async {
      final app = await open(tester);
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      await backend.signOut(tester);
      await app.expectStack('/auth');
      await app.settle();
      expect(_signedOut, findsOneWidget);
      expect(app.overflows, isEmpty);
      await app.close();
    });
  }

  testWidgets('a session refused during start-up is explained too', (
    tester,
  ) async {
    await backend.signIn(tester);
    final app = await pumpShell(tester, passedAuthGate: false, settle: false);
    await backend.signOut(tester);
    await app.expectStack('/auth');
    await app.settle();
    expect(_signedOut, findsOneWidget);
    await app.close();
  });

  testWidgets('a session that ends while an earlier deletion is being checked '
      'does not promise that everything is still here', (tester) async {
    await backend.signIn(tester);
    final account = Completer<Object?>();
    backend.onAuth = (path, _) => path == 'user' ? account.future : null;
    final app = await pumpShell(
      tester,
      prefs: {accountDeletionMarkerKey: FakeBackend.userId},
      settle: false,
    );
    await app.settle();
    expect(backend.calls, contains('auth/user'));
    await backend.signOut(tester);
    await app.expectStack('/auth');
    await app.settle();
    expect(find.textContaining('confirm that your account'), findsOneWidget);
    expect(find.textContaining('still here'), findsNothing);
    account.complete(http.Response('{}', 500));
    await app.settle();
    await app.expectStack('/auth');
    await app.close();
  });

  testWidgets('a deletion that went through unseen is finished at the next '
      'launch', (tester) async {
    await backend.signIn(tester);
    backend.onAuth = (path, _) => path == 'user'
        ? http.Response(
            '{"code":"user_not_found","message":"User not found"}',
            403,
            headers: {
              'content-type': 'application/json',
              'x-supabase-api-version': '2024-01-01',
            },
          )
        : null;
    backend.rpc['complete_account_deletion'] = (_) => {'remaining': []};
    final app = await pumpShell(
      tester,
      prefs: {accountDeletionMarkerKey: FakeBackend.userId},
      settle: false,
    );
    await app.settle(20);
    await app.expectStack('/auth');
    expect(find.text('Your account was deleted.'), findsOneWidget);
    expect(find.textContaining('still here'), findsNothing);
    expect(SupabaseService.instance.isSignedIn, isFalse);
    expect(backend.calls, isNot(contains('rpc/delete_my_account')));
    await app.close();
  });

  testWidgets('Delete account is only held open while it is deleting', (
    tester,
  ) async {
    var app = await open(tester);
    app.router.push('/delete-account');
    await app.settle();
    await backend.signOut(tester);
    await app.settle(10);
    await app.expectStack('/auth');
    expect(_signedOut, findsOneWidget);
    expect(find.textContaining('still here'), findsOneWidget);
    await app.close();

    final answer = Completer<Object?>();
    backend.rpc['delete_my_account'] = (_) => answer.future;
    app = await open(tester);
    app.router.routerDelegate.navigatorKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => DeleteAccountScreen(
          service: AccountDeletionService.forClient(Supabase.instance.client),
        ),
      ),
    );
    await app.settle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirm')),
      DeleteAccountScreen.confirmationWord,
    );
    await app.settle();
    await app.tap(find.text('Delete my account'));
    await backend.signOut(tester);
    await app.settle(20);
    expect(find.text('Deleting…'), findsOneWidget);
    answer.completeError(http.ClientException('no route'));
    await app.settle(12);
    await app.expectStack('/auth');
    expect(find.textContaining('confirm that your account'), findsOneWidget);
    expect(find.textContaining('still here'), findsNothing);
    expect(app.errors, isEmpty);
    await app.close();
  });
}
