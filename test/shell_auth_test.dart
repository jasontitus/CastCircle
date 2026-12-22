import 'package:castcircle/data/services/deep_link_service.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/shell_harness.dart';

const _resetReply =
    'If that email has an account, we\'ve sent a reset link. Open it to choose '
    'a new password, then sign in here.';

http.Response _authError(int status, String code, String message) =>
    FakeBackend.jsonResponse({
      'code': status,
      'error_code': code,
      'msg': message,
    }, status);

void main() {
  final backend = FakeBackend.instance;
  setUpAll(backend.start);
  setUp(backend.reset);

  /// Reset links may be asked for through a client of their own.
  void testReset(String name, WidgetTesterCallback body) => testWidgets(
    name,
    (tester) => http.runWithClient(() => body(tester), backend.client),
  );

  Future<ShellApp> openWithEmail(WidgetTester tester) async {
    final app = await pumpShell(tester, passedAuthGate: false);
    await app.expectStack('/auth');
    await tester.enterText(
      find.widgetWithText(TextField, 'Email'),
      FakeBackend.email,
    );
    return app;
  }

  testReset('asking for a reset link sends one', (tester) async {
    backend.onAuth = (path, _) => const <String, Object?>{};
    final app = await openWithEmail(tester);
    await app.tap(find.text('Forgot password?'));
    expect(backend.calls, ['auth/recover']);
    expect(find.text(_resetReply), findsOneWidget);
    await app.close();
  });

  testReset('the reply does not reveal who has an account', (tester) async {
    for (final answer in [
      _authError(429, 'over_email_send_rate_limit', 'only after 40 seconds'),
      _authError(400, 'user_not_found', 'User not found'),
    ]) {
      backend.onAuth = (path, _) => answer;
      final app = await openWithEmail(tester);
      await app.tap(find.text('Forgot password?'));
      expect(find.text(_resetReply), findsOneWidget);
      await app.close();
    }
  });

  testReset('a reset link needs an email address and a connection', (
    tester,
  ) async {
    backend.onAuth = (path, _) => throw http.ClientException('no route');
    final app = await pumpShell(tester, passedAuthGate: false);
    await app.tap(find.text('Forgot password?'));
    expect(backend.calls, isEmpty);
    expect(
      find.textContaining('Enter your email address above'),
      findsOneWidget,
    );

    await tester.enterText(
      find.widgetWithText(TextField, 'Email'),
      FakeBackend.email,
    );
    await app.tap(find.text('Forgot password?'));
    expect(find.textContaining('Couldn\'t reach the server'), findsOneWidget);
    expect(find.text(_resetReply), findsNothing);
    await app.close();
  });

  testWidgets('the password can be shown and hidden', (tester) async {
    final app = await openWithEmail(tester);
    bool hidden() => tester
        .widget<TextField>(find.widgetWithText(TextField, 'Password'))
        .obscureText;
    expect(hidden(), isTrue);
    await app.tap(find.byTooltip('Show password'));
    expect(hidden(), isFalse);
    await app.tap(find.byTooltip('Hide password'));
    expect(hidden(), isTrue);
    await app.close();
  });

  testWidgets('an unknown failure is not shown raw', (tester) async {
    backend.onAuth = (path, _) => throw http.ClientException('no route');
    final app = await openWithEmail(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'a long password',
    );
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    expect(find.textContaining('Couldn\'t reach the server'), findsOneWidget);
    expect(find.textContaining('Exception'), findsNothing);
    expect(SupabaseService.instance.isSignedIn, isFalse);
    await app.close();
  });

  testWidgets('an invite is still there after confirming the email', (
    tester,
  ) async {
    backend.rpc['lookup_production_by_join_code'] = (_) => null;
    final app = await pumpShell(tester, passedAuthGate: false);
    app.container.read(pendingJoinProvider.notifier).state = const PendingJoin(
      code: 'ABC234',
      characterName: 'OPHELIA',
    );
    await app.settle();
    // No session until the address is confirmed.
    backend.onAuth = (path, _) => path == 'signup' ? FakeBackend.user() : null;
    await tester.enterText(
      find.widgetWithText(TextField, 'Email'),
      FakeBackend.email,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'a long password',
    );
    await app.tap(find.widgetWithText(FilledButton, 'Create Account'));
    await app.expectStack('/auth');
    expect(app.container.read(pendingJoinProvider)?.code, 'ABC234');

    await app.tap(find.text('I confirmed — sign in'));
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await app.settle();
    await app.expectStack('/join');
    expect(find.text('ABC234'), findsOneWidget);
    await app.close();
    await backend.signOut(tester);
  });
}
