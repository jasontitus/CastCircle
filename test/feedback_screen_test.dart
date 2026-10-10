import 'dart:async';

import 'package:castcircle/core/constants.dart';
import 'package:castcircle/data/services/feedback_service.dart';
import 'package:castcircle/features/feedback/feedback_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

const _env = FeedbackEnvironment(
  appVersion: '0.1.1+168',
  platform: 'ios Version 26.0',
);

/// Pumps a two-route app (home → feedback) the way the real router reaches
/// the screen, so "send, then return to where you were" is actually exercised.
Future<void> _pump(
  WidgetTester tester, {
  required FeedbackService service,
  Future<bool> Function(Uri)? launchEmail,
  Size size = const Size(400, 800),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final router = GoRouter(
    initialLocation: '/',
    routes: [
      GoRoute(
        path: '/',
        builder: (context, state) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => context.push('/feedback'),
              child: const Text('OPEN FEEDBACK'),
            ),
          ),
        ),
      ),
      GoRoute(
        path: '/feedback',
        builder: (context, state) => FeedbackScreen(
          service: service,
          environment: Future.value(_env),
          launchEmail: launchEmail,
        ),
      ),
    ],
  );
  addTearDown(router.dispose);

  await tester.pumpWidget(
    MaterialApp.router(
      routerConfig: router,
      theme: ThemeData.dark(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
    ),
  );
  await tester.tap(find.text('OPEN FEEDBACK'));
  await tester.pumpAndSettle();
}

// By key: FilledButton.icon builds a private subclass, which
// find.widgetWithText(FilledButton, …) does not match.
Finder get _sendButton => find.byKey(const Key('feedback-send'));

Future<void> _tapSend(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('cannot send an empty report', (tester) async {
    var calls = 0;
    await _pump(
      tester,
      service: FeedbackService.forTesting(insert: (_) async => calls++),
    );

    expect(tester.widget<ButtonStyleButton>(_sendButton).onPressed, isNull);

    await tester.enterText(find.byKey(const Key('feedback-message')), '   ');
    await tester.pump();
    expect(tester.widget<ButtonStyleButton>(_sendButton).onPressed, isNull);
    expect(calls, 0);
  });

  testWidgets('sends the typed report and returns to the previous screen', (
    tester,
  ) async {
    Map<String, dynamic>? row;
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (r) async => row = r,
        logLines: () => const ['log-a'],
      ),
    );

    await tester.tap(find.text('Idea'));
    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'Let me loop one scene.',
    );
    await tester.enterText(
      find.byKey(const Key('feedback-email')),
      'actor@example.com',
    );
    await tester.pump();
    await _tapSend(tester, _sendButton);

    expect(row, isNotNull);
    expect(row!['label'], 'feedback');
    expect(row!['user_email'], 'actor@example.com');
    expect(row!['content'], contains('Kind: idea'));
    expect(row!['content'], contains('Let me loop one scene.'));
    expect(row!['content'], contains('log-a'));

    // Back where they were, and told it went.
    expect(find.text('OPEN FEEDBACK'), findsOneWidget);
    expect(find.byType(FeedbackScreen), findsNothing);
    expect(find.textContaining('your feedback was sent'), findsOneWidget);
    // Let the toast's auto-dismiss timer finish before the test ends.
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('pre-fills the reply address for a signed-in tester', (
    tester,
  ) async {
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (_) async {},
        userId: () => 'user-1',
        userEmail: () => 'account@example.com',
      ),
    );

    expect(
      tester
          .widget<TextField>(find.byKey(const Key('feedback-email')))
          .controller!
          .text,
      'account@example.com',
    );
  });

  testWidgets('turning the log off sends none of it', (tester) async {
    Map<String, dynamic>? row;
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (r) async => row = r,
        logLines: () => const ['log-a'],
      ),
    );

    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'No log please.',
    );
    await tester.pump();
    await tester.ensureVisible(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    await _tapSend(tester, _sendButton);

    expect(row!['entry_count'], 0);
    expect(row!['content'], isNot(contains('log-a')));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a refused send stays put, keeps the text, and offers email', (
    tester,
  ) async {
    Uri? launched;
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        // What a guest gets from a server without the guest-feedback policy.
        insert: (_) async => throw const PostgrestException(
          message: 'new row violates row-level security policy',
          code: '42501',
        ),
      ),
      launchEmail: (uri) async {
        launched = uri;
        return true;
      },
    );

    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'Sign-up email never arrived.',
    );
    await tester.pump();
    await _tapSend(tester, _sendButton);

    // Still on the form — nothing claims success.
    expect(find.byType(FeedbackScreen), findsOneWidget);
    expect(find.text('Not sent'), findsOneWidget);
    expect(find.textContaining('your feedback was sent'), findsNothing);
    expect(find.text('Sign-up email never arrived.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);

    final emailButton = find.byKey(const Key('feedback-email-fallback'));
    expect(find.text('Send by email'), findsOneWidget);
    await tester.ensureVisible(emailButton);
    await tester.pumpAndSettle();
    await tester.tap(emailButton);
    await tester.pumpAndSettle();

    expect(launched, isNotNull);
    expect(launched!.scheme, 'mailto');
    expect(launched!.path, AppConstants.feedbackEmail);
    expect(
      Uri.splitQueryString(launched!.query)['body'],
      contains('Sign-up email never arrived.'),
    );
    // The mail app is open, but only they can press send there.
    expect(find.byType(FeedbackScreen), findsOneWidget);
    expect(find.textContaining('Press send in your mail app'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('a retry after a failure can succeed', (tester) async {
    var attempts = 0;
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (_) async {
          attempts++;
          if (attempts == 1) throw const FormatException('connection reset');
        },
      ),
    );

    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'Second time lucky.',
    );
    await tester.pump();
    await _tapSend(tester, _sendButton);
    expect(find.text('Not sent'), findsOneWidget);

    expect(find.text('Try again'), findsOneWidget);
    await _tapSend(tester, _sendButton);

    expect(attempts, 2);
    expect(find.byType(FeedbackScreen), findsNothing);
    expect(find.textContaining('your feedback was sent'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a retry of the same text reuses its id; edited text gets a '
      'new one', (tester) async {
    final ids = <Object?>[];
    var fail = true;
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (row) async {
          ids.add(row['id']);
          if (fail) throw const FormatException('socket closed');
        },
      ),
    );
    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'It froze.',
    );
    await tester.pump();
    await _tapSend(tester, _sendButton);
    await _tapSend(tester, _sendButton);
    expect(ids, hasLength(2));
    expect(ids[0], ids[1]);

    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'It froze on the second scene.',
    );
    // Typing refocused the field and scrolled the form; settle first.
    await tester.pumpAndSettle();
    fail = false;
    await _tapSend(tester, _sendButton);

    expect(ids, hasLength(3));
    expect(ids[2], isNot(ids[0]));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('clearing the reply field sends no address, even signed in', (
    tester,
  ) async {
    Map<String, dynamic>? row;
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (r) async => row = r,
        userId: () => 'user-1',
        userEmail: () => 'account@example.com',
      ),
    );
    expect(find.textContaining('Linked to your account'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('feedback-email')), '');
    await tester.enterText(find.byKey(const Key('feedback-message')), 'Hi.');
    await tester.pump();
    await _tapSend(tester, _sendButton);

    expect(row!['user_id'], 'user-1');
    expect(row!['user_email'], isNull);
    expect(row!['content'], contains('Reply-to: (none given)'));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('leaving is held while a send is in flight, so a failure is '
      'seen and the text survives', (tester) async {
    final gate = Completer<void>();
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (_) async {
          await gate.future;
          throw const FormatException('socket closed');
        },
      ),
    );
    await tester.enterText(
      find.byKey(const Key('feedback-message')),
      'Half an hour of notes.',
    );
    await tester.pump();
    await tester.ensureVisible(_sendButton);
    await tester.pumpAndSettle();
    await tester.tap(_sendButton);
    await tester.pump();

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(FeedbackScreen), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Not sent'), findsOneWidget);
    expect(find.text('Half an hour of notes.'), findsOneWidget);
  });

  testWidgets('shows the log that would be attached, without leaving the '
      'form', (tester) async {
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (_) async {},
        logLines: () => const ['[GEN] first line', '[NET] second line'],
      ),
    );

    final viewLog = find.byKey(const Key('feedback-view-log'));
    await tester.ensureVisible(viewLog);
    await tester.pumpAndSettle();
    await tester.tap(viewLog);
    await tester.pumpAndSettle();

    expect(find.textContaining('[NET] second line'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(FeedbackScreen), findsOneWidget);
  });

  testWidgets('no overflow on a narrow phone at large text scale', (
    tester,
  ) async {
    await _pump(
      tester,
      service: FeedbackService.forTesting(
        insert: (_) async => throw const FormatException('offline'),
      ),
      size: const Size(360, 640),
      textScale: 1.6,
    );
    expect(tester.takeException(), isNull);

    // The failure card is the tallest state of the form.
    await tester.enterText(find.byKey(const Key('feedback-message')), 'Hi');
    await tester.pump();
    await _tapSend(tester, _sendButton);
    expect(find.text('Not sent'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
