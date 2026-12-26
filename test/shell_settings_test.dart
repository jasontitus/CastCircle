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
      expect(find.text('Beta · Version 9.8.7 (654)'), findsOneWidget);
      app.router.pop();
      await app.settle();
      await app.tap(find.byTooltip('About CastCircle'));
      expect(find.text('Beta 9.8.7 (654)'), findsOneWidget);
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

  // The rules of deleting are in the account_deletion and delete_account_screen
  // tests. Here: the whole app, with the real client.
  group('delete account', () {
    Future<ShellApp> openSignedIn(WidgetTester tester) async {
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
      backend.tables['productions'] = (_) => [
        {'id': 'p2', 'title': 'Hamlet'},
      ];
      await _tap(app, find.text('Delete account'));
      await app.expectStack('/ > /settings > /delete-account');
      await app.settle();
      return app;
    }

    Future<void> confirm(ShellApp app) async {
      await app.tester.enterText(
        find.byKey(const Key('delete-account-confirm')),
        DeleteAccountScreen.confirmationWord,
      );
      await app.settle();
      await app.tap(find.text('Delete my account'));
    }

    testWidgets('lists what goes, asks first, then clears this device', (
      tester,
    ) async {
      final app = await openSignedIn(tester);
      final answer = Completer<Object?>();
      backend.rpc['delete_my_account'] = (_) => answer.future;
      backend.rpc['complete_account_deletion'] = (_) => {'remaining': []};
      int requests() =>
          backend.calls.where((c) => c == 'rpc/delete_my_account').length;
      final pdf = File('$documentsPath/scripts/p2.pdf');
      final export = File('$documentsPath/exports/hamlet.txt');
      for (final file in [pdf, export]) {
        file.createSync(recursive: true);
      }
      expect(find.text('“Hamlet”'), findsOneWidget);
      expect(find.text('“Only Here”'), findsOneWidget);

      await app.tap(find.text('Delete my account'));
      expect(requests(), 0, reason: 'nothing was typed to confirm');

      await confirm(app);
      expect(requests(), 1);
      expect(find.text('Deleting…'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await app.settle();
      expect(find.text('Deleting…'), findsOneWidget);

      answer.complete({'deleted': true, 'objects': <String>[]});
      await app.settle(20);
      await app.expectStack('/auth');
      expect(find.textContaining('still here'), findsNothing);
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

    testWidgets('a server that cannot do it says so and keeps everything', (
      tester,
    ) async {
      final app = await openSignedIn(tester);
      await confirm(app);
      await app.settle();
      expect(find.textContaining('Nothing was deleted'), findsOneWidget);
      expect(find.text('Tell us it failed'), findsOneWidget);
      expect(SupabaseService.instance.isSignedIn, isTrue);
      expect(app.container.read(productionsProvider), hasLength(2));
      await app.close();
      await backend.signOut(tester);
    });
  });
}
