import 'package:castcircle/app.dart';
import 'package:castcircle/features/auth/auth_screen.dart';
import 'package:castcircle/features/feedback/feedback_screen.dart';
import 'package:castcircle/main.dart' show sharedPreferencesProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User, UserIdentity;

User _user({List<UserIdentity>? identities}) => User(
  id: '11111111-1111-4111-8111-111111111111',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-10-10T00:00:00Z',
  identities: identities,
);

const _identity = UserIdentity(
  id: '11111111-1111-4111-8111-111111111111',
  userId: '11111111-1111-4111-8111-111111111111',
  identityData: {},
  identityId: '22222222-2222-4222-8222-222222222222',
  provider: 'email',
  createdAt: '2026-10-10T00:00:00Z',
  lastSignInAt: '2026-10-10T00:00:00Z',
);

/// The real app, first launch: no session, no skipped-auth preference.
Future<void> _pumpFreshInstall(WidgetTester tester) async {
  tester.view.physicalSize = const Size(400, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      child: const CastCircleApp(),
    ),
  );
  await tester.pumpAndSettle();
  // DeepLinkService gives the (absent, under test) platform 2s to answer the
  // cold-start link lookup; let that timeout fire so no timer outlives the
  // test.
  await tester.pump(const Duration(seconds: 3));
}

void main() {
  group('sign-up for an address that already has an account', () {
    // With email confirmation on, the server answers a duplicate sign-up with
    // a placeholder user and no email. See signUpHitExistingAccount.
    test('an empty identity list means the account already exists', () {
      expect(signUpHitExistingAccount(_user(identities: const [])), isTrue);
    });

    test('a new sign-up carries its email identity', () {
      expect(
        signUpHitExistingAccount(_user(identities: const [_identity])),
        isFalse,
      );
    });

    test('an absent identity list is not treated as a duplicate', () {
      expect(signUpHitExistingAccount(_user()), isFalse);
      expect(signUpHitExistingAccount(null), isFalse);
    });
  });

  group('before any account', () {
    testWidgets('a fresh install lands on sign-in with a way past it', (
      tester,
    ) async {
      await _pumpFreshInstall(tester);

      expect(find.byType(AuthScreen), findsOneWidget);
      expect(find.text('New here? Create an account'), findsOneWidget);
      expect(find.text('Continue without account'), findsOneWidget);
    });

    testWidgets('feedback is reachable from the sign-in screen', (
      tester,
    ) async {
      await _pumpFreshInstall(tester);

      final link = find.text('Trouble signing in? Tell us');
      await tester.ensureVisible(link);
      await tester.pumpAndSettle();
      await tester.tap(link);
      await tester.pumpAndSettle();

      // Not bounced back to /auth by the gate.
      expect(find.byType(FeedbackScreen), findsOneWidget);
      expect(find.byKey(const Key('feedback-send')), findsOneWidget);
    });

    testWidgets('the rest of the app is still behind the gate', (tester) async {
      await _pumpFreshInstall(tester);

      GoRouter.of(tester.element(find.byType(AuthScreen))).push('/settings');
      await tester.pumpAndSettle();

      expect(find.byType(AuthScreen), findsOneWidget);
      expect(find.text('Jump-back lines'), findsNothing);
    });

    test('only feedback sits outside the gate', () {
      expect(isOpenRoute('/feedback'), isTrue);
      for (final gated in [
        // Upload, clear-log and crash-test tools: not for a signed-out user.
        '/debug-log',
        '/',
        '/settings',
        '/production',
        '/join',
        '/delete-account',
      ]) {
        expect(isOpenRoute(gated), isFalse, reason: gated);
      }
    });
  });
}
