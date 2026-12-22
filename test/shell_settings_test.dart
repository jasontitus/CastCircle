import 'dart:async';
import 'dart:io';

import 'package:castcircle/app.dart';
import 'package:castcircle/data/services/supabase_service.dart';
import 'package:castcircle/features/settings/delete_account_screen.dart';
import 'package:castcircle/features/settings/settings_screen.dart';
import 'package:castcircle/main.dart';
import 'package:castcircle/providers/production_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/shell_harness.dart';

/// Scroll [finder] into view and tap it.
Future<void> _tap(ShellApp app, Finder finder) async {
  await app.tester.scrollUntilVisible(
    finder,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await app.settle(2);
  await app.tap(finder);
}

void main() {
  final backend = FakeBackend.instance;
  setUpAll(backend.start);
  setUp(backend.reset);

  Future<ShellApp> open(WidgetTester tester) async {
    final app = await pumpShell(tester, size: const Size(390, 1600));
    app.router.push('/settings');
    await app.settle();
    return app;
  }

  group('settings', () {
    // First: the version is read once and kept, and a future made in one
    // test's fake clock does not answer in the next.
    testWidgets('the installed version is shown here and in About', (
      tester,
    ) async {
      final app = await open(tester);
      expect(find.text('Version 9.8.7 (654)'), findsOneWidget);
      app.router.pop();
      await app.settle();
      await app.tap(find.byTooltip('About CastCircle'));
      expect(find.text('Version 9.8.7 (654)'), findsOneWidget);
      await app.close();
    });

    testWidgets('a guest can sign in with one tap', (tester) async {
      final app = await open(tester);
      expect(find.text('Sign Out'), findsNothing);
      expect(find.text('Delete account'), findsNothing);
      await app.tap(find.text('Sign in or create an account'));
      await app.expectStack('/auth');
      await app.close();
    });

    testWidgets('signing out asks first', (tester) async {
      await backend.signIn(tester);
      final app = await open(tester);
      expect(find.text(FakeBackend.email), findsOneWidget);

      await app.tap(find.text('Sign Out'));
      await app.tap(find.text('Cancel'));
      expect(SupabaseService.instance.isSignedIn, isTrue);
      await app.expectStack('/ > /settings');

      await app.tap(find.text('Sign Out'));
      await app.tap(find.widgetWithText(FilledButton, 'Sign Out'));
      expect(SupabaseService.instance.isSignedIn, isFalse);
      await app.expectStack('/auth');
      await app.close();
    });

    testWidgets('signing out offline works and shows no raw error', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(tester);
      backend.onAuth = (path, _) => throw http.ClientException('no route');
      await app.tap(find.text('Sign Out'));
      await app.tap(find.widgetWithText(FilledButton, 'Sign Out'));
      await app.expectStack('/auth');
      expect(find.textContaining('server couldn\'t be reached'), findsOne);
      expect(find.textContaining('no route'), findsNothing);
      await app.close();
    });

    testWidgets('the control that did nothing is gone', (tester) async {
      final app = await open(tester);
      expect(find.text('Jump-back trigger'), findsNothing);
      expect(find.text('Jump back'), findsOneWidget);
      await app.close();
    });

    testWidgets('the web editor link can be shared on an iPad', (tester) async {
      final app = await open(tester);
      await _tap(app, find.text('Edit on the Web'));
      expect(sharedTexts, hasLength(1));
      expect(sharedWithOrigin, isTrue);
      await app.close();
    });

    testWidgets('timing and debug items are under Advanced', (tester) async {
      final app = await open(tester);
      const advanced = ['Words that must match', 'Voice test', 'Debug log'];
      for (final title in advanced) {
        expect(find.text(title), findsNothing);
      }
      await app.tap(find.text('Advanced'));
      for (final title in advanced) {
        expect(find.text(title, skipOffstage: false), findsOneWidget);
      }
      await app.close();
    });

    testWidgets('strictness is chosen in words', (tester) async {
      final app = await open(tester);
      int threshold() => app.container.read(matchThresholdProvider);
      ChoiceChip chip(String label) =>
          tester.widget(find.widgetWithText(ChoiceChip, label));
      expect(chip('Normal').selected, isTrue);
      final normal = threshold();

      await app.tap(find.text('Relaxed'));
      expect(threshold(), lessThan(normal));
      await app.tap(find.text('Exact'));
      expect(threshold(), greaterThan(normal));
      expect(chip('Exact').selected, isTrue);

      app.container.read(matchThresholdProvider.notifier).state = 65;
      await app.settle();
      expect(find.text('Set to 65% in Advanced'), findsOneWidget);
      await app.close();
    });
  });

  group('delete account', () {
    Future<ShellApp> openWith(
      WidgetTester tester, {
      required Future<void> Function() delete,
    }) async {
      await backend.signIn(tester);
      final app = await open(tester);
      final productions = app.container.read(productionsProvider.notifier);
      await productions.add(testProduction(title: 'Only Here'));
      await productions.add(
        testProduction(
          id: 'p2',
          title: 'Hamlet',
          organizerId: FakeBackend.userId,
        ),
      );
      app.router.routerDelegate.navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => DeleteAccountScreen(
            loadImpact: () async => const [
              AccountDeletionImpact(
                productionId: 'p2',
                title: 'Hamlet',
                castCount: 4,
              ),
            ],
            deleteAccount: delete,
          ),
        ),
      );
      await app.settle();
      return app;
    }

    testWidgets('is reached from Settings and copes with an older server', (
      tester,
    ) async {
      await backend.signIn(tester);
      final app = await open(tester);
      await _tap(app, find.text('Delete account'));
      await app.expectStack('/ > /settings > /delete-account');
      expect(find.textContaining('jason@tiltastech.com'), findsOneWidget);
      expect(find.text('Delete my account'), findsNothing);
      expect(SupabaseService.instance.isSignedIn, isTrue);
      await app.close();
      await backend.signOut(tester);
    });

    testWidgets('lists what goes, asks twice, then signs out', (tester) async {
      var deletions = 0;
      final finish = Completer<void>();
      final app = await openWith(
        tester,
        delete: () {
          deletions++;
          return finish.future;
        },
      );
      final pdf = File('$documentsPath/scripts/p2.pdf');
      final export = File('$documentsPath/exports/hamlet.txt');
      for (final file in [pdf, export]) {
        file.createSync(recursive: true);
      }
      expect(find.text('Hamlet'), findsOneWidget);
      expect(find.text('4 other people will lose it'), findsOneWidget);
      expect(find.text('Only Here'), findsOneWidget);

      await app.tap(find.text('Delete my account'));
      expect(deletions, 0);
      await app.tap(find.text('Keep my account'));
      expect(deletions, 0);

      await app.tap(find.text('Delete my account'));
      await app.tap(find.text('Delete for good'));
      expect(deletions, 1);
      expect(find.text('Deleting your account…'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await app.settle();
      expect(find.text('Deleting your account…'), findsOneWidget);

      finish.complete();
      await app.settle();
      await app.expectStack('/auth');
      expect(SupabaseService.instance.isSignedIn, isFalse);
      expect(app.container.read(authGatePassedProvider), isFalse);
      final left = await tester.runAsync(
        () => app.container
            .read(databaseProvider)
            .getAllProductions(FakeBackend.userId),
      );
      expect(left, isEmpty);
      expect(pdf.existsSync(), isFalse);
      expect(export.existsSync(), isFalse);
      await app.close();
    });

    testWidgets('a failure says so plainly and keeps everything', (
      tester,
    ) async {
      final app = await openWith(
        tester,
        delete: () async => throw http.ClientException('no route'),
      );
      await app.tap(find.text('Delete my account'));
      await app.tap(find.text('Delete for good'));
      expect(find.textContaining('jason@tiltastech.com'), findsOneWidget);
      expect(find.textContaining('no route'), findsNothing);
      expect(find.text('Delete my account'), findsOneWidget);
      expect(SupabaseService.instance.isSignedIn, isTrue);
      expect(app.container.read(productionsProvider), hasLength(2));
      await app.close();
      await backend.signOut(tester);
    });
  });
}
