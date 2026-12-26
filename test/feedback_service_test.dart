import 'dart:convert';

import 'package:castcircle/core/constants.dart';
import 'package:castcircle/data/services/feedback_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

const _env = FeedbackEnvironment(
  appVersion: '0.1.1+168',
  platform: 'ios Version 26.0',
);

FeedbackDraft _draft({
  String id = '11111111-1111-4111-8111-111111111111',
  FeedbackKind kind = FeedbackKind.problem,
  String message = 'Cue mode stopped listening after my third line.',
  String? replyTo,
  bool includeLog = true,
}) => FeedbackDraft(
  id: id,
  kind: kind,
  message: message,
  replyTo: replyTo,
  includeLog: includeLog,
);

void main() {
  group('report contents', () {
    test('leads with what a reader needs before the log', () {
      final service = FeedbackService.forTesting(insert: (_) async {});
      final report = service.composeReport(
        _draft(replyTo: ' actor@example.com '),
        _env,
        const [],
      );

      expect(report.logEntryCount, 0);
      expect(report.content, startsWith('CastCircle feedback\n'));
      expect(report.content, contains('Kind: problem'));
      expect(report.content, contains('App: 0.1.1+168'));
      expect(report.content, contains('Platform: ios Version 26.0'));
      expect(report.content, contains('Account: guest'));
      expect(report.content, contains('Reply-to: actor@example.com'));
      expect(
        report.content,
        contains('Message:\nCue mode stopped listening after my third line.'),
      );
      expect(report.content, isNot(contains('Diagnostic log')));
    });

    test('says so when no reply address was given', () {
      final service = FeedbackService.forTesting(
        insert: (_) async {},
        userId: () => 'user-1',
      );
      final report = service.composeReport(
        _draft(replyTo: '   '),
        _env,
        const [],
      );
      expect(report.content, contains('Reply-to: (none given)'));
      expect(report.content, contains('Account: signed in'));
    });

    test('attaches the log after the message, oldest first', () {
      final service = FeedbackService.forTesting(insert: (_) async {});
      final report = service.composeReport(_draft(), _env, const [
        'first',
        'second',
        'third',
      ]);

      expect(report.logEntryCount, 3);
      expect(report.content, contains('--- Diagnostic log (3 entries) ---'));
      expect(report.content, endsWith('first\nsecond\nthird'));
      expect(
        report.content.indexOf('Message:'),
        lessThan(report.content.indexOf('Diagnostic log')),
      );
    });

    test('an oversized log is trimmed to its newest entries', () {
      final service = FeedbackService.forTesting(insert: (_) async {});
      // 500 entries of ~1 KB: well over the cap.
      final lines = [for (var i = 0; i < 500; i++) 'entry $i ${'x' * 1000}'];
      final report = service.composeReport(_draft(), _env, lines);

      expect(
        utf8.encode(report.content).length,
        lessThanOrEqualTo(FeedbackService.maxContentBytes),
      );
      expect(report.logEntryCount, lessThan(500));
      expect(report.logEntryCount, greaterThan(50));
      // The newest entry survives; the oldest is what gets dropped.
      expect(report.content, contains('entry 499 '));
      expect(report.content, isNot(contains('entry 0 ')));
      expect(
        report.content,
        contains('newest ${report.logEntryCount} of 500 entries'),
      );
      // Still chronological after trimming.
      expect(
        report.content.indexOf('entry 498 '),
        lessThan(report.content.indexOf('entry 499 ')),
      );
    });

    test('the cap is in bytes, as the server counts it', () {
      final service = FeedbackService.forTesting(insert: (_) async {});
      // Four bytes a character: 60,000 characters would pass a character
      // count of 100,000 and be 240,000 bytes on the wire.
      final lines = [for (var i = 0; i < 300; i++) 'entry $i ${'😀' * 100}'];
      final report = service.composeReport(
        _draft(message: 'é' * FeedbackService.maxMessageLength),
        _env,
        lines,
      );

      expect(
        utf8.encode(report.content).length,
        lessThanOrEqualTo(FeedbackService.maxContentBytes),
      );
      expect(report.content, contains('entry 299 '));
    });

    test('a message past the limit cannot push the report over the cap', () {
      final service = FeedbackService.forTesting(insert: (_) async {});
      final report = service.composeReport(
        // 'Z' appears nowhere in the header, so the count is the message's.
        _draft(message: 'Z' * (FeedbackService.maxMessageLength + 5000)),
        _env,
        const [],
      );
      expect(
        'Z'.allMatches(report.content).length,
        FeedbackService.maxMessageLength,
      );
    });
  });

  group('submit', () {
    test('a signed-in report is attributed to the account', () async {
      Map<String, dynamic>? row;
      final service = FeedbackService.forTesting(
        insert: (r) async => row = r,
        userId: () => 'user-1',
        userEmail: () => 'account@example.com',
        logLines: () => const ['a', 'b'],
      );

      await service.submit(_draft(), _env);

      expect(row, isNotNull);
      expect(row!['id'], '11111111-1111-4111-8111-111111111111');
      expect(row!['user_id'], 'user-1');
      // No reply address in the draft: none is sent, account or not.
      expect(row!['user_email'], isNull);
      expect(row!['label'], FeedbackService.reportLabel);
      expect(row!['entry_count'], 2);
      expect(row!['content'], contains('Cue mode stopped listening'));
      expect(row!['content'], endsWith('a\nb'));
    });

    test('a send whose answer was lost is not stored twice: the retry is '
        'recognised by its id', () async {
      final stored = <String, Map<String, dynamic>>{};
      var attempts = 0;
      final service = FeedbackService.forTesting(
        insert: (row) async {
          attempts++;
          final id = row['id'] as String;
          if (stored.containsKey(id)) {
            throw const PostgrestException(
              message: 'duplicate key value violates unique constraint',
              code: '23505',
            );
          }
          stored[id] = row;
          // The first attempt lands, but its answer never arrives.
          if (attempts == 1) throw const FormatException('socket closed');
        },
      );

      await expectLater(
        service.submit(_draft(), _env),
        throwsA(isA<FeedbackSendException>()),
      );
      // "Try again" with the same draft.
      await service.submit(_draft(), _env);

      expect(attempts, 2);
      expect(stored, hasLength(1));
    });

    test('different feedback is a different row', () async {
      final ids = <Object?>[];
      final service = FeedbackService.forTesting(
        insert: (row) async => ids.add(row['id']),
      );

      await service.submit(_draft(), _env);
      await service.submit(
        _draft(id: '22222222-2222-4222-8222-222222222222'),
        _env,
      );

      expect(ids.toSet(), hasLength(2));
    });

    test('the reply address is the one typed', () async {
      Map<String, dynamic>? row;
      final service = FeedbackService.forTesting(
        insert: (r) async => row = r,
        userId: () => 'user-1',
        userEmail: () => 'account@example.com',
      );

      await service.submit(_draft(replyTo: 'other@example.com'), _env);

      expect(row!['user_email'], 'other@example.com');
    });

    test('a guest report carries no user id — the shape the guest policy '
        'accepts', () async {
      Map<String, dynamic>? row;
      final service = FeedbackService.forTesting(
        insert: (r) async => row = r,
        logLines: () => const ['a'],
      );

      await service.submit(_draft(), _env);

      expect(row!.containsKey('user_id'), isTrue);
      expect(row!['user_id'], isNull);
      expect(row!['user_email'], isNull);
      expect(row!['label'], 'feedback');
      expect(row!['content'], contains('Account: guest'));
    });

    test('leaving the log off sends none of it', () async {
      Map<String, dynamic>? row;
      final service = FeedbackService.forTesting(
        insert: (r) async => row = r,
        logLines: () => const ['secret-ish log line'],
      );

      await service.submit(_draft(includeLog: false), _env);

      expect(row!['entry_count'], 0);
      expect(row!['content'], isNot(contains('secret-ish log line')));
    });

    test('with no cloud it fails loudly and sends nothing', () async {
      var calls = 0;
      final service = FeedbackService.forTesting(
        insert: (_) async => calls++,
        cloudReady: () => false,
      );

      await expectLater(
        service.submit(_draft(), _env),
        throwsA(
          isA<FeedbackSendException>().having(
            (e) => e.failure,
            'failure',
            FeedbackFailure.cloudUnavailable,
          ),
        ),
      );
      expect(calls, 0);
    });

    test('a server refusal is reported as rejected', () async {
      final service = FeedbackService.forTesting(
        insert: (_) async => throw const PostgrestException(
          message: 'new row violates row-level security policy',
          code: '42501',
        ),
      );

      await expectLater(
        service.submit(_draft(), _env),
        throwsA(
          isA<FeedbackSendException>()
              .having((e) => e.failure, 'failure', FeedbackFailure.rejected)
              .having((e) => e.detail, 'detail', '42501'),
        ),
      );
    });

    test('a dropped connection is reported as a network failure', () async {
      final service = FeedbackService.forTesting(
        insert: (_) async => throw const FormatException('socket closed'),
      );

      await expectLater(
        service.submit(_draft(), _env),
        throwsA(
          isA<FeedbackSendException>().having(
            (e) => e.failure,
            'failure',
            FeedbackFailure.network,
          ),
        ),
      );
    });

    test('every failure has something to tell the user', () {
      for (final failure in FeedbackFailure.values) {
        expect(FeedbackSendException(failure).userMessage, isNotEmpty);
      }
    });
  });

  group('email fallback', () {
    test('addresses the developer and survives a round trip', () {
      final service = FeedbackService.forTesting(
        insert: (_) async {},
        logLines: () => const ['log line one'],
      );
      final draft = _draft(message: 'It stopped & never came back?\nTwice.');

      final uri = service.emailUri(draft, _env);

      expect(uri.scheme, 'mailto');
      expect(uri.path, AppConstants.feedbackEmail);
      // Spaces must be %20: mail apps show a '+' literally.
      expect(uri.toString(), isNot(contains('+')));
      expect(uri.toString(), contains('It%20stopped%20%26%20never'));

      final params = Uri.splitQueryString(uri.query);
      expect(params['subject'], 'CastCircle feedback (problem, 0.1.1+168)');
      expect(params['body'], contains('It stopped & never came back?\nTwice.'));
      expect(params['body'], contains('log line one'));
    });

    test('carries only the tail of a long log', () {
      final service = FeedbackService.forTesting(
        insert: (_) async {},
        logLines: () => [for (var i = 0; i < 400; i++) 'entry $i ${'x' * 80}'],
      );

      final body = service.emailBody(_draft(), _env);

      expect(body, contains('entry 399 '));
      expect(body, isNot(contains('entry 0 ')));
      expect(body.length, lessThan(FeedbackService.maxEmailLogLength + 1000));
    });

    test('omits the log when the tester turned it off', () {
      final service = FeedbackService.forTesting(
        insert: (_) async {},
        logLines: () => const ['log line one'],
      );
      expect(
        service.emailBody(_draft(includeLog: false), _env),
        isNot(contains('log line one')),
      );
    });
  });
}
