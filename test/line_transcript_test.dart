import 'dart:convert';
import 'dart:io';

import 'package:castcircle/data/services/line_transcript.dart';
import 'package:castcircle/data/services/stt_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Hamlet's "Get thee to a nunnery" speech as bundled in the demo.
String _nunneryLine() {
  final demo = File('assets/demo/hamlet_demo.txt').readAsLinesSync();
  final start = demo.indexWhere((l) => l.startsWith('Get thee to a nunnery.'));
  final end = demo.indexWhere((l) => l.trim().isEmpty, start);
  return demo.sublist(start, end).join(' ');
}

/// The take recorded on build 170 (2026-10-10), as transcribed from the
/// audio: the whole speech, said once, in 34 seconds. Split where the
/// sentences fall, so the tests can start the recognizer over between them.
const _take = [
  'get thee to a nunnery',
  'why wouldst thou be a breeder of sinners',
  'I am myself indifferent honest but yet I could accuse me of such things '
      'that were better my mother had not borne me',
  'I am very proud revengeful ambitious and with more offenses at my back '
      'than I have thoughts to put them in imaginations to give them shape '
      'or time to act them in',
  'what should such fellows as I do crawling beneath the earth and heaven',
  'we are errant knaves all believe none of us',
  'go thy ways to a nunnery',
  "where's your father",
];

/// The partial results a recognizer emits while hearing [words] after it has
/// already shown [before]: one more word each time.
Iterable<String> _growing(String words, {String before = ''}) sync* {
  final heard = before.isEmpty ? <String>[] : before.split(' ');
  for (final word in words.split(' ')) {
    heard.add(word);
    yield heard.join(' ');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final line = _nunneryLine();

  group('LineTranscript', () {
    test('the bundled line is the one the take was recorded against', () {
      expect(line, startsWith('Get thee to a nunnery.'));
      expect(line, endsWith('Where’s your father?'));
    });

    test('text that only grows is passed through', () {
      final transcript = LineTranscript();
      var out = '';
      for (final partial in _growing(_take.join(' '))) {
        out = transcript.update(partial);
      }
      expect(out, _take.join(' '));
      expect(transcript.restartsInSession, 0);
    });

    test('the recognizer starting over inside a session loses nothing', () {
      // No final result, no error: the next partial just holds the newest
      // words. Whichever sentence it happens at, the speech must end as a
      // complete match with its ending heard.
      for (var cut = 1; cut < _take.length; cut++) {
        final transcript = LineTranscript();
        var out = '';
        for (final partial in _growing(_take.sublist(0, cut).join(' '))) {
          out = transcript.update(partial);
        }
        final beforeRestart = SttService.matchScore(line, out);
        for (final partial in _growing(_take.sublist(cut).join(' '))) {
          out = transcript.update(partial);
          expect(
            SttService.matchScore(line, out),
            greaterThanOrEqualTo(beforeRestart),
            reason: 'restart before "${_take[cut]}", at "$partial"',
          );
        }
        expect(transcript.restartsInSession, 1, reason: 'cut $cut');
        expect(
          SttService.matchScore(line, out),
          greaterThan(0.8),
          reason: 'restart before "${_take[cut]}"',
        );
        expect(SttService.heardLineEnding(line, out), isTrue);
      }
    });

    test('scored against only the newest words, the same speech fails: the '
        'field result', () {
      final tail = _take.sublist(6).join(' ');
      expect(SttService.matchScore(line, tail), lessThan(0.15));
    });

    test('starting over several times in one speech loses nothing', () {
      final transcript = LineTranscript();
      var out = '';
      for (final sentence in _take) {
        for (final partial in _growing(sentence)) {
          out = transcript.update(partial);
        }
      }
      expect(SttService.matchScore(line, out), greaterThan(0.8));
      expect(SttService.heardLineEnding(line, out), isTrue);
    });

    test('a new start that opens with the same words as the old one is '
        'still kept apart from it', () {
      // "I am myself indifferent honest…" then, after the restart,
      // "I am very proud…": the first two words coincide.
      final transcript = LineTranscript();
      var out = '';
      for (final partial in _growing(_take[2])) {
        out = transcript.update(partial);
      }
      for (final partial in _growing(_take[3])) {
        out = transcript.update(partial);
      }
      expect(out, '${_take[2]} ${_take[3]}');
    });

    test('a final result that comes back empty does not wipe the session', () {
      final transcript = LineTranscript();
      for (final partial in _growing(_take.sublist(0, 4).join(' '))) {
        transcript.update(partial);
      }
      transcript.update('');
      transcript.endSession();
      expect(transcript.text, _take.sublist(0, 4).join(' '));
    });

    test('sessions ending at each pause accumulate', () {
      final transcript = LineTranscript();
      for (final sentence in _take) {
        for (final partial in _growing(sentence)) {
          transcript.update(partial);
        }
        transcript.endSession();
      }
      expect(transcript.text, _take.join(' '));
      expect(transcript.restartsInSession, 0);
    });

    test('a revision of the last words is honoured, not kept twice', () {
      final transcript = LineTranscript();
      transcript.update('I am myself indifferent on is but');
      final out = transcript.update('I am myself indifferent honest');
      expect(out, 'I am myself indifferent honest');
      expect(transcript.restartsInSession, 0);
    });

    test('a retracted guess is honoured: words the recognizer filled in from '
        'its hint and then took back do not stay in the transcript', () {
      // The recognizer can complete the whole line from the hint it was
      // given, unheard. If the transcript kept that, the line would count
      // as finished two words in.
      final transcript = LineTranscript();
      transcript.update(_take.join(' '));
      var out = '';
      for (final partial in _growing(_take[0])) {
        out = transcript.update(partial);
      }
      expect(out, _take[0]);
      // ...and the recognizer dropping a word as it goes ("to nunnery")
      // shifts every later word without making this a fresh start.
      for (final partial in _growing(
        'why wouldst thou be breeder of sinners',
        before: 'get thee to nunnery',
      )) {
        out = transcript.update(partial);
      }
      expect(out, 'get thee to nunnery why wouldst thou be breeder of sinners');
      expect(SttService.heardLineEnding(line, out), isFalse);
      expect(transcript.restartsInSession, 0);
    });

    test('reset starts a new line', () {
      final transcript = LineTranscript();
      transcript.update('get thee to a nunnery');
      transcript.endSession();
      transcript.reset();
      expect(transcript.text, isEmpty);
      expect(transcript.update('are you fair'), 'are you fair');
    });
  });

  group('the recognizer\'s own results for the take', () {
    // Every result SFSpeechRecognizer produced for the recorded take, in
    // order, captured by scripts/stt-replay with the app's request settings
    // (macOS, on-device, 2026-10-10).
    final results =
        (jsonDecode(
                  File(
                    'test/fixtures/nunnery_recognizer_results.json',
                  ).readAsStringSync(),
                )
                as List)
            .cast<Map<String, dynamic>>();

    test('the capture shows the failure: its text starts over, and what is '
        'left at the end is 5% of the line', () {
      final lengths = [
        for (final r in results) (r['text'] as String).split(' ').length,
      ];
      var biggestDrop = 0;
      for (var i = 1; i < lengths.length; i++) {
        final drop = lengths[i - 1] - lengths[i];
        if (drop > biggestDrop) biggestDrop = drop;
      }
      expect(biggestDrop, greaterThan(50));
      expect(results.where((r) => r['final'] == true), hasLength(1));
      expect(
        SttService.matchScore(line, results.last['text'] as String),
        closeTo(0.05, 0.02),
      );
    });

    test('kept whole, the same results are a match with the ending heard, '
        'and the score never falls back', () {
      final transcript = LineTranscript();
      var best = 0.0;
      for (final result in results) {
        final text = transcript.update(result['text'] as String);
        final score = SttService.matchScore(line, text);
        expect(score, greaterThanOrEqualTo(best - 0.03), reason: text);
        if (score > best) best = score;
        if (result['final'] == true) transcript.endSession();
      }
      expect(transcript.restartsInSession, 1);
      expect(SttService.matchScore(line, transcript.text), greaterThan(0.7));
      expect(SttService.heardLineEnding(line, transcript.text), isTrue);
    });
  });

  group('SttService, driven through the platform channel', () {
    const channel = MethodChannel('com.lineguide/apple_stt');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final listenSessions = <int>[];

    Future<void> native(String method, Map<String, Object?> arguments) =>
        messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          ),
          (_) {},
        );

    Future<void> partials(Iterable<String> texts) async {
      for (final text in texts) {
        await native('onResult', {
          'sessionId': listenSessions.last,
          'text': text,
          'isFinal': false,
        });
      }
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      listenSessions.clear();
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'initialize':
            return true;
          case 'listen':
            listenSessions.add((call.arguments as Map)['sessionId'] as int);
            return true;
        }
        return null;
      });
      expect(await SttService.instance.init(), isTrue);
    });

    tearDown(() async {
      await SttService.instance.stop();
      messenger.setMockMethodCallHandler(channel, null);
    });

    test('a 34-second speech whose text the recognizer starts over late on '
        'ends as a match with its ending heard', () async {
      final heard = <String>[];
      await SttService.instance.listen(continuous: true, onResult: heard.add);

      // Everything up to "believe none of us", in one session...
      await partials(_growing(_take.sublist(0, 6).join(' ')));
      final beforeRestart = SttService.matchScore(line, heard.last);
      expect(beforeRestart, greaterThan(0.7));

      // ...then the recognizer's text starts again from nothing.
      await partials(_growing(_take.sublist(6).join(' ')));

      expect(listenSessions, hasLength(1), reason: 'no new session was needed');
      // What the log reports for the line: every result, every word kept.
      expect(
        SttService.instance.resultCount,
        _take.join(' ').split(' ').length,
      );
      expect(
        SttService.instance.heardWordCount,
        _take.join(' ').split(' ').length,
      );
      expect(
        SttService.matchScore(line, heard.last),
        greaterThanOrEqualTo(beforeRestart),
      );
      expect(SttService.heardLineEnding(line, heard.last), isTrue);
    });

    test('a session that ends mid-line carries its text into the next, even '
        'when its final result comes back empty', () async {
      final heard = <String>[];
      await SttService.instance.listen(continuous: true, onResult: heard.add);

      await partials(_growing(_take.sublist(0, 4).join(' ')));
      await native('onResult', {
        'sessionId': listenSessions.last,
        'text': '',
        'isFinal': true,
      });
      await native('onDone', {'sessionId': listenSessions.last});
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(listenSessions, hasLength(2), reason: 'listening restarted');

      await partials(_growing(_take.sublist(4).join(' ')));

      expect(SttService.matchScore(line, heard.last), greaterThan(0.8));
      expect(SttService.heardLineEnding(line, heard.last), isTrue);
    });

    test('the next line starts from nothing', () async {
      final heard = <String>[];
      await SttService.instance.listen(continuous: true, onResult: heard.add);
      await partials(_growing(_take.join(' ')));

      await SttService.instance.listen(continuous: true, onResult: heard.add);
      await partials(['are you fair']);

      expect(heard.last, 'are you fair');
      expect(SttService.instance.resultCount, 1);
      expect(SttService.instance.heardWordCount, 3);
    });
  });
}
