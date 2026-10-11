import 'dart:async';
import 'dart:io';

import 'package:castcircle/features/rehearsal/line_capture.dart';
import 'package:flutter_test/flutter_test.dart';

/// The native recorder as far as this matters: one recording at a time, and
/// a start while one is active is refused (ALREADY_RECORDING).
class _Recorder {
  bool active = false;
  bool broken = false;
  int stops = 0;
  Completer<void>? holdStart;

  Future<bool> start() async {
    await holdStart?.future;
    if (broken || active) return false;
    active = true;
    return true;
  }

  Future<Map<String, dynamic>?> stop() async {
    stops++;
    if (!active) return null;
    active = false;
    return {'path': 'take.m4a', 'durationMs': 1200};
  }
}

void main() {
  late _Recorder recorder;
  late LineCapture capture;
  final log = <String>[];

  setUp(() {
    recorder = _Recorder();
    log.clear();
    capture = LineCapture(stop: recorder.stop, log: log.add);
  });

  Future<CaptureStart> begin({bool wanted = true}) =>
      capture.begin(recorder.start, stillWanted: () => wanted);

  test('leaving a line ends its recording, so the next line can record '
      '(field: Restart Scene, then "Couldn\'t record your line")', () async {
    expect(await begin(), CaptureStart.started);

    capture.abandon(); // Restart Scene, Back, Pause, closing the screen

    expect(recorder.active, isFalse);
    expect(capture.isActive, isFalse);
    expect(await begin(), CaptureStart.started);
    expect(recorder.active, isTrue);
  });

  test('a recording left running by anything else is cleared, not reported '
      'as a microphone problem', () async {
    recorder.active = true; // nobody here started it

    expect(await begin(), CaptureStart.started);
    expect(recorder.active, isTrue);
    expect(log.single, contains('refused to start'));
  });

  test('a recorder that really cannot start is a failure the actor is told '
      'about', () async {
    recorder.broken = true;

    expect(await begin(), CaptureStart.failed);
    expect(capture.isActive, isFalse);
  });

  test('a line left while the recorder was starting does not leave a '
      'recording running', () async {
    expect(await begin(wanted: false), CaptureStart.abandoned);

    expect(recorder.active, isFalse);
    expect(capture.isActive, isFalse);
  });

  test('when the next line starts before the last start has answered, the '
      'recording that remains is the next line\'s', () async {
    recorder.holdStart = Completer<void>();
    var firstWanted = true;
    final first = capture.begin(recorder.start, stillWanted: () => firstWanted);
    firstWanted = false; // the actor moved on
    final second = begin();
    recorder.holdStart!.complete();

    expect(await first, CaptureStart.abandoned);
    expect(await second, CaptureStart.started);
    expect(recorder.active, isTrue);
    expect(capture.isActive, isTrue);
  });

  test('ending returns the take once, and a later abandon stops nothing '
      'twice', () async {
    await begin();

    final take = await capture.end();
    expect(take, {'path': 'take.m4a', 'durationMs': 1200});
    expect(await capture.end(), isNull);
    capture.abandon();
    expect(recorder.stops, 1);
  });

  test('ending claims the recording at once: leaving the line straight '
      'after does not end it a second time', () async {
    await begin();

    final take = capture.end();
    capture.abandon();

    expect(await take, isNotNull);
    expect(recorder.stops, 1);
  });

  group('the rehearsal screen', () {
    final source = File(
      'lib/features/rehearsal/rehearsal_screen.dart',
    ).readAsStringSync();

    test('ends the recording wherever a line is left', () {
      final start = source.indexOf('void _invalidateLineSession() {');
      final body = source.substring(start, source.indexOf('\n  }\n', start));
      expect(body, contains('_capture.abandon();'));
      // Every exit goes through it.
      for (final exit in [
        '_advanceLine',
        '_jumpBack',
        '_restartScene',
        '_pauseForInterruption',
        '_togglePause',
        '_completeScene',
      ]) {
        final at = source.indexOf(RegExp('void $exit\\('));
        expect(at, greaterThan(0), reason: exit);
        final next = source.indexOf('\n  }\n', at);
        expect(
          source.substring(at, next),
          contains('_invalidateLineSession();'),
          reason: exit,
        );
      }
    });

    test('starts and stops recordings only through LineCapture', () {
      expect(
        RegExp(r'_stt\.stopRecording\(').allMatches(source),
        isEmpty,
        reason: 'a direct stop leaves LineCapture believing it is recording',
      );
      final starts = RegExp(
        r'_stt\.(startRecording|startLineCapture)\(',
      ).allMatches(source);
      expect(starts, isNotEmpty);
      for (final m in starts) {
        final before = source.substring(m.start - 80, m.start);
        expect(before, contains('_capture.begin('), reason: m.group(0));
      }
    });
  });
}
